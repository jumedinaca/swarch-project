package cache

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

// ErrNil indica una respuesta RESP2 nula ($-1 / *-1), equivalente a cache miss.
var ErrNil = errors.New("redis: nil")

type redisConn struct {
	netConn net.Conn
	reader  *bufio.Reader
	writer  *bufio.Writer
}

func (c *redisConn) close() {
	_ = c.netConn.Close()
}

// RedisClient es un cliente RESP2 ligero con pool de conexiones en stdlib.
// Soporta URLs redis://[:pass@]host:port[/db] para conectar directamente a DB 2
// sin agregar dependencias externas a go.mod.
type RedisClient struct {
	addr     string
	password string
	db       int
	timeout  time.Duration
	pool     chan *redisConn
	closed   atomic.Bool
}

// NewRedisClient crea un cliente Redis con pool acotado a partir de REDIS_URL.
func NewRedisClient(rawURL string, timeout time.Duration, maxPool int) (*RedisClient, error) {
	parsed, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil {
		return nil, fmt.Errorf("invalid REDIS_URL: %w", err)
	}
	if parsed.Scheme != "redis" {
		return nil, fmt.Errorf("unsupported REDIS_URL scheme %q (expected redis)", parsed.Scheme)
	}
	host := parsed.Hostname()
	if host == "" {
		return nil, fmt.Errorf("REDIS_URL missing host")
	}
	port := parsed.Port()
	if port == "" {
		port = "6379"
	}

	var password string
	if parsed.User != nil {
		if p, ok := parsed.User.Password(); ok {
			password = p
		}
	}

	db := 0
	dbPath := strings.TrimPrefix(parsed.Path, "/")
	if dbPath != "" {
		parsedDB, err := strconv.Atoi(dbPath)
		if err != nil || parsedDB < 0 || parsedDB > 15 {
			return nil, fmt.Errorf("invalid Redis DB index %q", dbPath)
		}
		db = parsedDB
	}

	if timeout <= 0 {
		timeout = 250 * time.Millisecond
	}
	if maxPool <= 0 {
		maxPool = 32
	}

	return &RedisClient{
		addr:     net.JoinHostPort(host, port),
		password: password,
		db:       db,
		timeout:  timeout,
		pool:     make(chan *redisConn, maxPool),
	}, nil
}

// DB devuelve el índice de base de datos Redis configurado (ej. 2 para Cache-Aside).
func (r *RedisClient) DB() int {
	return r.db
}

// Close cierra todas las conexiones inactivas del pool.
func (r *RedisClient) Close() error {
	if !r.closed.CompareAndSwap(false, true) {
		return nil
	}
	for {
		select {
		case c := <-r.pool:
			c.close()
		default:
			return nil
		}
	}
}

func (r *RedisClient) deadlineFor(ctx context.Context) time.Time {
	d := time.Now().Add(r.timeout)
	if ctxDeadline, ok := ctx.Deadline(); ok && ctxDeadline.Before(d) {
		return ctxDeadline
	}
	return d
}

func (r *RedisClient) dial(ctx context.Context) (*redisConn, error) {
	dialCtx, cancel := context.WithDeadline(ctx, r.deadlineFor(ctx))
	defer cancel()

	var dialer net.Dialer
	nc, err := dialer.DialContext(dialCtx, "tcp", r.addr)
	if err != nil {
		return nil, err
	}

	conn := &redisConn{
		netConn: nc,
		reader:  bufio.NewReaderSize(nc, 16*1024),
		writer:  bufio.NewWriterSize(nc, 8*1024),
	}

	if err := nc.SetDeadline(r.deadlineFor(ctx)); err != nil {
		conn.close()
		return nil, err
	}

	if r.password != "" {
		if _, err := execSingle(conn, "AUTH", r.password); err != nil {
			conn.close()
			return nil, fmt.Errorf("redis AUTH failed: %w", err)
		}
	}

	if r.db != 0 {
		if _, err := execSingle(conn, "SELECT", strconv.Itoa(r.db)); err != nil {
			conn.close()
			return nil, fmt.Errorf("redis SELECT %d failed: %w", r.db, err)
		}
	}

	_ = nc.SetDeadline(time.Time{})
	return conn, nil
}

func (r *RedisClient) acquire(ctx context.Context) (*redisConn, bool, error) {
	if r.closed.Load() {
		return nil, false, errors.New("redis client closed")
	}
	select {
	case c := <-r.pool:
		return c, true, nil
	default:
		c, err := r.dial(ctx)
		return c, false, err
	}
}

func (r *RedisClient) release(c *redisConn) {
	if c == nil {
		return
	}
	if r.closed.Load() {
		c.close()
		return
	}
	_ = c.netConn.SetDeadline(time.Time{})
	select {
	case r.pool <- c:
	default:
		c.close()
	}
}

func (r *RedisClient) do(ctx context.Context, retryable bool, args ...string) (any, error) {
	for attempt := 0; attempt < 2; attempt++ {
		conn, fromPool, err := r.acquire(ctx)
		if err != nil {
			return nil, err
		}

		if err := conn.netConn.SetDeadline(r.deadlineFor(ctx)); err != nil {
			conn.close()
			if fromPool && retryable && attempt == 0 {
				continue
			}
			return nil, err
		}

		val, err := execSingle(conn, args...)
		if err != nil {
			if errors.Is(err, ErrNil) {
				r.release(conn)
				return nil, ErrNil
			}
			// Error de protocolo o de socket: descartar conexión del pool.
			var redisErr redisProtoError
			if errors.As(err, &redisErr) {
				r.release(conn)
				return nil, err
			}
			conn.close()
			if fromPool && retryable && attempt == 0 {
				continue
			}
			return nil, err
		}

		r.release(conn)
		return val, nil
	}
	return nil, errors.New("redis command failed after retry")
}

// Ping comprueba conectividad con Redis.
func (r *RedisClient) Ping(ctx context.Context) error {
	_, err := r.do(ctx, true, "PING")
	return err
}

// Get obtiene el valor crudo de una clave. Devuelve (nil, false, nil) en cache miss.
func (r *RedisClient) Get(ctx context.Context, key string) ([]byte, bool, error) {
	val, err := r.do(ctx, true, "GET", key)
	if errors.Is(err, ErrNil) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	b, ok := val.([]byte)
	if !ok {
		return nil, false, fmt.Errorf("unexpected GET reply type %T", val)
	}
	return b, true, nil
}

// MGet consulta varias claves en un único RTT. Las claves inexistentes regresan como "".
func (r *RedisClient) MGet(ctx context.Context, keys ...string) ([]string, error) {
	if len(keys) == 0 {
		return []string{}, nil
	}
	args := make([]string, 0, len(keys)+1)
	args = append(args, "MGET")
	args = append(args, keys...)

	val, err := r.do(ctx, true, args...)
	if err != nil {
		return nil, err
	}
	arr, ok := val.([]any)
	if !ok {
		return nil, fmt.Errorf("unexpected MGET reply type %T", val)
	}
	out := make([]string, len(arr))
	for i, item := range arr {
		if item == nil {
			out[i] = ""
			continue
		}
		if b, ok := item.([]byte); ok {
			out[i] = string(b)
		}
	}
	return out, nil
}

// SetEX almacena una clave con tiempo de expiración en segundos (mínimo 1 s).
func (r *RedisClient) SetEX(ctx context.Context, key string, value []byte, ttl time.Duration) error {
	seconds := int(ttl.Seconds())
	if seconds < 1 {
		seconds = 1
	}
	_, err := r.do(ctx, false, "SET", key, string(value), "EX", strconv.Itoa(seconds))
	return err
}

// IncrWithTTL incrementa un contador y renueva su TTL en un solo pipeline (1 RTT).
func (r *RedisClient) IncrWithTTL(ctx context.Context, key string, ttl time.Duration) (int64, error) {
	seconds := int(ttl.Seconds())
	if seconds < 1 {
		seconds = 1
	}

	for attempt := 0; attempt < 2; attempt++ {
		conn, fromPool, err := r.acquire(ctx)
		if err != nil {
			return 0, err
		}

		if err := conn.netConn.SetDeadline(r.deadlineFor(ctx)); err != nil {
			conn.close()
			if fromPool && attempt == 0 {
				continue
			}
			return 0, err
		}

		if err := writeCommand(conn.writer, "INCR", key); err != nil {
			conn.close()
			if fromPool && attempt == 0 {
				continue
			}
			return 0, err
		}
		if err := writeCommand(conn.writer, "EXPIRE", key, strconv.Itoa(seconds)); err != nil {
			conn.close()
			return 0, err
		}
		if err := conn.writer.Flush(); err != nil {
			conn.close()
			if fromPool && attempt == 0 {
				continue
			}
			return 0, err
		}

		incrVal, err1 := readReply(conn.reader)
		if err1 != nil {
			conn.close()
			return 0, err1
		}
		if _, err2 := readReply(conn.reader); err2 != nil {
			conn.close()
			return 0, err2
		}

		r.release(conn)
		n, ok := incrVal.(int64)
		if !ok {
			return 0, fmt.Errorf("unexpected INCR reply type %T", incrVal)
		}
		return n, nil
	}
	return 0, errors.New("redis IncrWithTTL failed")
}

// --- Codificación y decodificación RESP2 ---

type redisProtoError struct {
	msg string
}

func (e redisProtoError) Error() string {
	return "redis error: " + e.msg
}

func execSingle(conn *redisConn, args ...string) (any, error) {
	if err := writeCommand(conn.writer, args...); err != nil {
		return nil, err
	}
	if err := conn.writer.Flush(); err != nil {
		return nil, err
	}
	return readReply(conn.reader)
}

func writeCommand(w *bufio.Writer, args ...string) error {
	if _, err := w.WriteString("*" + strconv.Itoa(len(args)) + "\r\n"); err != nil {
		return err
	}
	for _, arg := range args {
		if _, err := w.WriteString("$" + strconv.Itoa(len(arg)) + "\r\n"); err != nil {
			return err
		}
		if _, err := w.WriteString(arg + "\r\n"); err != nil {
			return err
		}
	}
	return nil
}

func readLine(r *bufio.Reader) (string, error) {
	line, err := r.ReadString('\n')
	if err != nil {
		return "", err
	}
	if len(line) < 2 || line[len(line)-2] != '\r' {
		return "", fmt.Errorf("malformed RESP line %q", line)
	}
	return line[:len(line)-2], nil
}

func readReply(r *bufio.Reader) (any, error) {
	prefix, err := r.ReadByte()
	if err != nil {
		return nil, err
	}

	switch prefix {
	case '+':
		return readLine(r)
	case '-':
		msg, err := readLine(r)
		if err != nil {
			return nil, err
		}
		return nil, redisProtoError{msg: msg}
	case ':':
		line, err := readLine(r)
		if err != nil {
			return nil, err
		}
		return strconv.ParseInt(line, 10, 64)
	case '$':
		line, err := readLine(r)
		if err != nil {
			return nil, err
		}
		n, err := strconv.Atoi(line)
		if err != nil {
			return nil, err
		}
		if n == -1 {
			return nil, ErrNil
		}
		buf := make([]byte, n+2)
		if _, err := io.ReadFull(r, buf); err != nil {
			return nil, err
		}
		return buf[:n], nil
	case '*':
		line, err := readLine(r)
		if err != nil {
			return nil, err
		}
		n, err := strconv.Atoi(line)
		if err != nil {
			return nil, err
		}
		if n == -1 {
			return nil, ErrNil
		}
		items := make([]any, n)
		for i := 0; i < n; i++ {
			v, err := readReply(r)
			if errors.Is(err, ErrNil) {
				items[i] = nil
				continue
			}
			if err != nil {
				return nil, err
			}
			items[i] = v
		}
		return items, nil
	default:
		return nil, fmt.Errorf("unexpected RESP prefix %q", prefix)
	}
}

// --- Operaciones usadas por el adaptador de interoperabilidad (Persona 7) ---

// SetNX guarda la clave solo si no existe (SET key value NX EX ttl).
// Devuelve true si la clave se creó y false si ya existía.
func (r *RedisClient) SetNX(ctx context.Context, key string, value []byte, ttl time.Duration) (bool, error) {
	seconds := int(ttl.Seconds())
	if seconds < 1 {
		seconds = 1
	}
	_, err := r.do(ctx, false, "SET", key, string(value), "NX", "EX", strconv.Itoa(seconds))
	if errors.Is(err, ErrNil) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return true, nil
}

// Del elimina una clave; no falla si no existe.
func (r *RedisClient) Del(ctx context.Context, key string) error {
	_, err := r.do(ctx, true, "DEL", key)
	return err
}
