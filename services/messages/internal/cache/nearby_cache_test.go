package cache

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"messages/internal/domain"
)

// miniRedisServer simula un servidor Redis RESP2 en memoria para probar el protocolo real.
type miniRedisServer struct {
	ln       net.Listener
	mu       sync.Mutex
	dbs      map[int]map[string]string
	lastDB   int
	wg       sync.WaitGroup
}

func startMiniRedis(t *testing.T) *miniRedisServer {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	s := &miniRedisServer{
		ln:  ln,
		dbs: make(map[int]map[string]string),
	}
	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			s.wg.Add(1)
			go func(c net.Conn) {
				defer s.wg.Done()
				defer c.Close()
				s.serveConn(c)
			}(conn)
		}
	}()
	return s
}

func (s *miniRedisServer) close() {
	_ = s.ln.Close()
	s.wg.Wait()
}

func (s *miniRedisServer) addr() string {
	return s.ln.Addr().String()
}

func (s *miniRedisServer) dbMap(db int) map[string]string {
	m, ok := s.dbs[db]
	if !ok {
		m = make(map[string]string)
		s.dbs[db] = m
	}
	return m
}

func (s *miniRedisServer) serveConn(c net.Conn) {
	r := bufio.NewReader(c)
	w := bufio.NewWriter(c)
	currentDB := 0

	for {
		args, err := readRESPCommand(r)
		if err != nil {
			return
		}
		if len(args) == 0 {
			continue
		}
		cmd := strings.ToUpper(args[0])

		s.mu.Lock()
		switch cmd {
		case "PING":
			_, _ = w.WriteString("+PONG\r\n")
		case "SELECT":
			db, _ := strconv.Atoi(args[1])
			currentDB = db
			s.lastDB = db
			_, _ = w.WriteString("+OK\r\n")
		case "GET":
			v, ok := s.dbMap(currentDB)[args[1]]
			if !ok {
				_, _ = w.WriteString("$-1\r\n")
			} else {
				_, _ = fmt.Fprintf(w, "$%d\r\n%s\r\n", len(v), v)
			}
		case "MGET":
			_, _ = fmt.Fprintf(w, "*%d\r\n", len(args)-1)
			for _, k := range args[1:] {
				v, ok := s.dbMap(currentDB)[k]
				if !ok {
					_, _ = w.WriteString("$-1\r\n")
				} else {
					_, _ = fmt.Fprintf(w, "$%d\r\n%s\r\n", len(v), v)
				}
			}
		case "SET":
			s.dbMap(currentDB)[args[1]] = args[2]
			_, _ = w.WriteString("+OK\r\n")
		case "INCR":
			cur, _ := strconv.ParseInt(s.dbMap(currentDB)[args[1]], 10, 64)
			cur++
			s.dbMap(currentDB)[args[1]] = strconv.FormatInt(cur, 10)
			_, _ = fmt.Fprintf(w, ":%d\r\n", cur)
		case "EXPIRE":
			_, _ = w.WriteString(":1\r\n")
		default:
			_, _ = w.WriteString("-ERR unknown command\r\n")
		}
		s.mu.Unlock()
		_ = w.Flush()
	}
}

func readRESPCommand(r *bufio.Reader) ([]string, error) {
	line, err := r.ReadString('\n')
	if err != nil {
		return nil, err
	}
	line = strings.TrimSuffix(line, "\r\n")
	if !strings.HasPrefix(line, "*") {
		return nil, fmt.Errorf("expected array, got %q", line)
	}
	n, err := strconv.Atoi(line[1:])
	if err != nil {
		return nil, err
	}
	args := make([]string, n)
	for i := 0; i < n; i++ {
		lenLine, err := r.ReadString('\n')
		if err != nil {
			return nil, err
		}
		lenLine = strings.TrimSuffix(lenLine, "\r\n")
		sz, err := strconv.Atoi(strings.TrimPrefix(lenLine, "$"))
		if err != nil {
			return nil, err
		}
		buf := make([]byte, sz+2)
		if _, err := io.ReadFull(r, buf); err != nil {
			return nil, err
		}
		args[i] = string(buf[:sz])
	}
	return args, nil
}

func TestNearbyCacheEndToEndOverRESP2(t *testing.T) {
	srv := startMiniRedis(t)
	defer srv.close()

	client, err := NewRedisClient("redis://"+srv.addr()+"/2", 500*time.Millisecond, 4)
	if err != nil {
		t.Fatalf("NewRedisClient: %v", err)
	}
	defer client.Close()

	nc := NewNearbyCache(client, 20*time.Second)
	ctx := context.Background()

	if err := nc.Ping(ctx); err != nil {
		t.Fatalf("Ping: %v", err)
	}
	if client.DB() != 2 || srv.lastDB != 2 {
		t.Fatalf("expected DB 2, got client=%d server=%d", client.DB(), srv.lastDB)
	}

	// 1. MISS inicial
	msgs, status, err := nc.Get(ctx, 4.6371, -74.0834, 500, 100)
	if err != nil || status != StatusMiss || msgs != nil {
		t.Fatalf("initial Get = (%v, %q, %v), want (nil, MISS, nil)", msgs, status, err)
	}

	// 2. Set + HIT desde coordenada cercana en la misma celda espacial
	expected := []*domain.Message{
		{
			ID:       uuid.New(),
			SenderID: uuid.New(),
			Content:  "Cache test",
			Location: domain.Location{Latitude: 4.6371, Longitude: -74.0834},
			Status:   domain.StatusPublished,
		},
	}
	if err := nc.Set(ctx, 4.6371, -74.0834, 500, 100, expected); err != nil {
		t.Fatalf("Set: %v", err)
	}

	got, status, err := nc.Get(ctx, 4.6372, -74.0833, 500, 100)
	if err != nil || status != StatusHit || len(got) != 1 || got[0].ID != expected[0].ID {
		t.Fatalf("second Get = (%v, %q, %v), want HIT with 1 msg", got, status, err)
	}

	// 3. Invalidar en un punto cercano (dentro del radio de 500 m) debe producir MISS inmediato
	if err := nc.InvalidateAt(ctx, 4.6380, -74.0840); err != nil {
		t.Fatalf("InvalidateAt: %v", err)
	}

	_, status, err = nc.Get(ctx, 4.6371, -74.0834, 500, 100)
	if err != nil || status != StatusMiss {
		t.Fatalf("post-invalidation Get status = %q err = %v, want MISS", status, err)
	}
}

func TestNearbyCacheFailsOpenWhenRedisDown(t *testing.T) {
	client, err := NewRedisClient("redis://127.0.0.1:1/2", 50*time.Millisecond, 2)
	if err != nil {
		t.Fatalf("NewRedisClient: %v", err)
	}
	defer client.Close()

	nc := NewNearbyCache(client, 20*time.Second)
	_, status, err := nc.Get(context.Background(), 4.6371, -74.0834, 500, 100)
	if err == nil || status != StatusBypass {
		t.Fatalf("expected error + BYPASS when Redis is down, got status=%q err=%v", status, err)
	}
}

func TestTileKeysCoverOverlappingRadius(t *testing.T) {
	// Mensaje publicado a ~1.2 km de la consulta con radio 2000 m debe compartir al menos una super-celda.
	queryTiles := TileKeysForQuery(4.6371, -74.0834, 2000)
	msgTile := TileKeyForPoint(4.6480, -74.0834)

	found := false
	for _, tk := range queryTiles {
		if tk == msgTile {
			found = true
			break
		}
	}
	if !found {
		t.Fatalf("expected msgTile %q in queryTiles %v", msgTile, queryTiles)
	}
}
