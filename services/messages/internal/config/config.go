package config

import (
	"fmt"
	"os"
	"strconv"
	"time"
)

type Config struct {
	DatabaseURL string
	Port        string

	JWTSecret string
	JWTIssuer string
	JWTLeeway time.Duration

	RabbitMQURL      string
	RabbitMQExchange string

	ModerationTimeout    time.Duration
	PendingSweepInterval time.Duration
	FailOpen             bool
	FailClosed           bool

	RedisURL           string
	CacheEnabled       bool
	CacheNearbyTTL     time.Duration
	RedisTimeout       time.Duration
	DefaultNearbyLimit int32
	MaxNearbyLimit     int32
}

func Load() (*Config, error) {
	databaseURL := os.Getenv("DATABASE_URL")
	port := os.Getenv("PORT")

	if databaseURL == "" {
		return nil, fmt.Errorf("DATABASE_URL is required")
	}

	if port == "" {
		port = "8080"
	}

	jwtSecret := os.Getenv("JWT_SECRET")
	if jwtSecret == "" {
		return nil, fmt.Errorf("JWT_SECRET is required")
	}
	if len(jwtSecret) < 32 {
		return nil, fmt.Errorf("JWT_SECRET must be at least 32 bytes")
	}

	jwtIssuer := envString("JWT_ISSUER", "geopicto-auth")
	jwtLeeway := time.Duration(envInt("JWT_LEEWAY_SECONDS", 10)) * time.Second

	rabbitMQURL := os.Getenv("RABBITMQ_URL")
	rabbitMQExchange := envString("RABBITMQ_EXCHANGE", "geopicto.events")

	moderationTimeout := time.Duration(envInt("MODERATION_TIMEOUT_SECONDS", 10)) * time.Second
	if moderationTimeout <= 0 {
		return nil, fmt.Errorf("MODERATION_TIMEOUT_SECONDS must be greater than zero")
	}

	sweepInterval := time.Duration(envInt("PENDING_SWEEP_INTERVAL_SECONDS", 5)) * time.Second
	if sweepInterval <= 0 {
		return nil, fmt.Errorf("PENDING_SWEEP_INTERVAL_SECONDS must be greater than zero")
	}

	failClosed := envBool("FAIL_CLOSED", false)
	// FAIL_CLOSED tiene prioridad si ambas variables quedan activas.
	failOpen := envBool("FAIL_OPEN", !failClosed)

	redisURL := os.Getenv("REDIS_URL")
	cacheEnabled := envBool("CACHE_ENABLED", true)

	cacheNearbyTTL := time.Duration(envInt("CACHE_NEARBY_TTL_SECONDS", 20)) * time.Second
	if cacheNearbyTTL <= 0 {
		return nil, fmt.Errorf("CACHE_NEARBY_TTL_SECONDS must be greater than zero")
	}

	redisTimeout := time.Duration(envInt("REDIS_TIMEOUT_MS", 250)) * time.Millisecond
	if redisTimeout <= 0 {
		return nil, fmt.Errorf("REDIS_TIMEOUT_MS must be greater than zero")
	}

	defaultNearbyLimit := int32(envInt("NEARBY_DEFAULT_LIMIT", 100))
	if defaultNearbyLimit <= 0 {
		return nil, fmt.Errorf("NEARBY_DEFAULT_LIMIT must be greater than zero")
	}

	maxNearbyLimit := int32(envInt("NEARBY_MAX_LIMIT", 200))
	if maxNearbyLimit < defaultNearbyLimit {
		return nil, fmt.Errorf("NEARBY_MAX_LIMIT must be greater than or equal to NEARBY_DEFAULT_LIMIT")
	}

	return &Config{
		DatabaseURL:          databaseURL,
		Port:                 port,
		JWTSecret:            jwtSecret,
		JWTIssuer:            jwtIssuer,
		JWTLeeway:            jwtLeeway,
		RabbitMQURL:          rabbitMQURL,
		RabbitMQExchange:     rabbitMQExchange,
		ModerationTimeout:    moderationTimeout,
		PendingSweepInterval: sweepInterval,
		FailOpen:             failOpen,
		FailClosed:           failClosed,
		RedisURL:             redisURL,
		CacheEnabled:         cacheEnabled,
		CacheNearbyTTL:       cacheNearbyTTL,
		RedisTimeout:         redisTimeout,
		DefaultNearbyLimit:   defaultNearbyLimit,
		MaxNearbyLimit:       maxNearbyLimit,
	}, nil
}

func envString(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}

func envInt(name string, fallback int) int {
	value := os.Getenv(name)
	if value == "" {
		return fallback
	}
	parsed, err := strconv.Atoi(value)
	if err != nil {
		return fallback
	}
	return parsed
}

func envBool(name string, fallback bool) bool {
	value := os.Getenv(name)
	if value == "" {
		return fallback
	}
	parsed, err := strconv.ParseBool(value)
	if err != nil {
		return fallback
	}
	return parsed
}
