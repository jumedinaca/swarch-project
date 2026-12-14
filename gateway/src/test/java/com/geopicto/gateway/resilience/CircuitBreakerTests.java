package com.geopicto.gateway.resilience;

import static org.assertj.core.api.Assertions.assertThat;

import java.io.IOException;
import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.Date;
import java.util.UUID;
import java.util.concurrent.TimeUnit;

import javax.crypto.SecretKey;

import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.web.reactive.server.WebTestClient;

import io.github.resilience4j.circuitbreaker.CircuitBreaker;
import io.github.resilience4j.circuitbreaker.CircuitBreakerConfig;
import io.github.resilience4j.circuitbreaker.CircuitBreakerRegistry;
import io.jsonwebtoken.Jwts;
import io.jsonwebtoken.security.Keys;
import okhttp3.mockwebserver.Dispatcher;
import okhttp3.mockwebserver.MockResponse;
import okhttp3.mockwebserver.MockWebServer;
import okhttp3.mockwebserver.RecordedRequest;
import okhttp3.mockwebserver.SocketPolicy;

/**
 * Circuit Breaker Pattern (P4, Rel 4): levanta el gateway completo contra dos
 * servicios simulados. "reputation" cambia de comportamiento en cada prueba
 * (sano, caido, lento, 503) y "messages" sigue sano, para comprobar que el
 * fallo de uno no se propaga al resto.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
class CircuitBreakerTests {

    private static final String SECRET = "test-secret-for-circuit-breaker-tests-0123456789";
    private static final String ISSUER = "geopicto-auth";

    private enum Mode { HEALTHY, DOWN, SLOW, ERROR_503 }

    private static volatile Mode reputationMode = Mode.HEALTHY;
    private static final MockWebServer reputation = start(new Dispatcher() {
        @Override
        public MockResponse dispatch(RecordedRequest request) {
            return switch (reputationMode) {
                case HEALTHY -> json("{\"score\":42}");
                // Corta la conexion sin responder: equivale a un contenedor caido.
                // (DISCONNECT_AT_START solo se respeta desde peek(), no aqui.)
                case DOWN -> new MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST);
                // Mas lento que el TimeLimiter de la prueba (300 ms).
                case SLOW -> json("{\"score\":42}").setHeadersDelay(2, TimeUnit.SECONDS);
                case ERROR_503 -> new MockResponse().setResponseCode(503);
            };
        }
    });
    private static final MockWebServer messages = start(new Dispatcher() {
        @Override
        public MockResponse dispatch(RecordedRequest request) {
            return json("[]");
        }
    });

    @Value("${local.server.port}")
    private int port;

    @Autowired
    private CircuitBreakerRegistry registry;

    private WebTestClient client;

    @DynamicPropertySource
    static void properties(DynamicPropertyRegistry props) {
        String reputationUrl = "http://localhost:" + reputation.getPort();
        String messagesUrl = "http://localhost:" + messages.getPort();
        props.add("REPUTATION_SERVICE_URL", () -> reputationUrl);
        props.add("MESSAGES_SERVICE_URL", () -> messagesUrl);
        for (String name : new String[] {"AUTH", "NETWORK", "PROFILE", "RATING"}) {
            props.add(name + "_SERVICE_URL", () -> messagesUrl);
        }
        props.add("SOCKET_GATEWAY_HTTP_URL", () -> messagesUrl);
        props.add("SOCKET_GATEWAY_WS_URL", () -> "ws://localhost:" + messages.getPort());
        props.add("JWT_SECRET", () -> SECRET);
        props.add("RATE_LIMIT_ENABLED", () -> "false");
        props.add("TOKEN_BLACKLIST_ENABLED", () -> "false");
        // Tiempos cortos para que la prueba no espere 3 s / 10 s reales.
        props.add("CIRCUIT_BREAKER_TIMEOUT", () -> "300ms");
        props.add("CIRCUIT_BREAKER_OPEN_WAIT", () -> "1s");
    }

    @AfterAll
    static void stop() throws IOException {
        reputation.shutdown();
        messages.shutdown();
    }

    @BeforeEach
    void setUp() {
        reputationMode = Mode.HEALTHY;
        registry.getAllCircuitBreakers().forEach(CircuitBreaker::reset);
        client = WebTestClient.bindToServer()
                .baseUrl("http://localhost:" + port)
                .responseTimeout(Duration.ofSeconds(10))
                .build();
    }

    @Test
    void thresholdsFromApplicationYmlAreApplied() {
        CircuitBreakerConfig config = registry.circuitBreaker("reputation").getCircuitBreakerConfig();
        assertThat(config.getSlidingWindowType()).isEqualTo(CircuitBreakerConfig.SlidingWindowType.COUNT_BASED);
        assertThat(config.getSlidingWindowSize()).isEqualTo(10);
        assertThat(config.getMinimumNumberOfCalls()).isEqualTo(5);
        assertThat(config.getFailureRateThreshold()).isEqualTo(50f);
        assertThat(config.getSlowCallDurationThreshold()).isEqualTo(Duration.ofSeconds(2));
        assertThat(config.getPermittedNumberOfCallsInHalfOpenState()).isEqualTo(3);
        assertThat(config.isAutomaticTransitionFromOpenToHalfOpenEnabled()).isTrue();
    }

    @Test
    void healthyServiceIsForwardedAndBreakerStaysClosed() {
        callReputation().expectStatus().isOk().expectBody().json("{\"score\":42}");
        assertThat(state("reputation")).isEqualTo(CircuitBreaker.State.CLOSED);
    }

    @Test
    void serviceDownAnswersFallbackWithRetryAfter() {
        reputationMode = Mode.DOWN;

        callReputation()
                .expectStatus().isEqualTo(503)
                .expectHeader().valueEquals(HttpHeaders.RETRY_AFTER, "1")
                .expectHeader().valueEquals("X-Circuit-Breaker", "reputation")
                .expectBody()
                .jsonPath("$.degraded").isEqualTo(true)
                .jsonPath("$.reason").isEqualTo("unavailable")
                .jsonPath("$.message").isNotEmpty();
    }

    @Test
    void breakerOpensAfterFailuresAndThenFailsFastWithoutCallingTheService() {
        reputationMode = Mode.DOWN;
        for (int i = 0; i < 5; i++) {
            callReputation().expectStatus().isEqualTo(503);
        }
        assertThat(state("reputation")).isEqualTo(CircuitBreaker.State.OPEN);

        int callsBefore = reputation.getRequestCount();
        long start = System.nanoTime();
        callReputation()
                .expectStatus().isEqualTo(503)
                .expectHeader().valueEquals("X-Circuit-Breaker-State", "OPEN")
                .expectBody().jsonPath("$.reason").isEqualTo("circuit_open");
        long elapsedMs = Duration.ofNanos(System.nanoTime() - start).toMillis();

        // Con el disyuntor abierto el servicio ni siquiera recibe la llamada.
        assertThat(reputation.getRequestCount()).isEqualTo(callsBefore);
        assertThat(elapsedMs).isLessThan(250);
    }

    @Test
    void slowServiceIsCutByTheTimeLimiterInsteadOfHanging() {
        reputationMode = Mode.SLOW;

        long start = System.nanoTime();
        callReputation()
                .expectStatus().isEqualTo(503)
                .expectBody().jsonPath("$.reason").isEqualTo("timeout");
        long elapsedMs = Duration.ofNanos(System.nanoTime() - start).toMillis();

        // Corta a los 300 ms de la prueba, no a los 2 s que tarda el servicio.
        assertThat(elapsedMs).isLessThan(1500);
    }

    @Test
    void upstream503CountsAsFailureAndUsesFallback() {
        reputationMode = Mode.ERROR_503;

        callReputation()
                .expectStatus().isEqualTo(503)
                .expectBody().jsonPath("$.reason").isEqualTo("upstream_error");
        assertThat(registry.circuitBreaker("reputation").getMetrics().getNumberOfFailedCalls()).isEqualTo(1);
    }

    @Test
    void breakerRecoversThroughHalfOpenWhenTheServiceComesBack() throws InterruptedException {
        reputationMode = Mode.DOWN;
        for (int i = 0; i < 5; i++) {
            callReputation().expectStatus().isEqualTo(503);
        }
        assertThat(state("reputation")).isEqualTo(CircuitBreaker.State.OPEN);

        reputationMode = Mode.HEALTHY;
        // wait-duration-in-open-state = 1 s en la prueba; transicion automatica.
        Thread.sleep(1300);
        assertThat(state("reputation")).isEqualTo(CircuitBreaker.State.HALF_OPEN);

        for (int i = 0; i < 3; i++) {
            callReputation().expectStatus().isOk();
        }
        assertThat(state("reputation")).isEqualTo(CircuitBreaker.State.CLOSED);
    }

    @Test
    void openBreakerDoesNotAffectOtherRoutes() {
        reputationMode = Mode.DOWN;
        for (int i = 0; i < 5; i++) {
            callReputation().expectStatus().isEqualTo(503);
        }
        assertThat(state("reputation")).isEqualTo(CircuitBreaker.State.OPEN);

        client.get().uri("/api/messages/nearby?lat=0&lng=0&radius=100")
                .exchange()
                .expectStatus().isOk()
                .expectBody().json("[]");
        assertThat(state("messages-nearby")).isEqualTo(CircuitBreaker.State.CLOSED);
    }

    @Test
    void rejectedByJwtAuthDoesNotCountForTheBreaker() {
        client.get().uri("/api/reputation/me").exchange().expectStatus().isUnauthorized();

        assertThat(registry.circuitBreaker("reputation").getMetrics().getNumberOfBufferedCalls()).isZero();
    }

    private WebTestClient.ResponseSpec callReputation() {
        return client.get().uri("/api/reputation/me")
                .header(HttpHeaders.AUTHORIZATION, "Bearer " + token())
                .exchange();
    }

    private CircuitBreaker.State state(String name) {
        return registry.circuitBreaker(name).getState();
    }

    private static String token() {
        SecretKey key = Keys.hmacShaKeyFor(SECRET.getBytes());
        Instant now = Instant.now();
        return Jwts.builder()
                .subject(UUID.randomUUID().toString())
                .issuer(ISSUER)
                .issuedAt(Date.from(now))
                .expiration(Date.from(now.plus(1, ChronoUnit.HOURS)))
                .signWith(key)
                .compact();
    }

    private static MockResponse json(String body) {
        return new MockResponse()
                .setResponseCode(200)
                .setHeader(HttpHeaders.CONTENT_TYPE, MediaType.APPLICATION_JSON_VALUE)
                .setBody(body);
    }

    private static MockWebServer start(Dispatcher dispatcher) {
        MockWebServer server = new MockWebServer();
        server.setDispatcher(dispatcher);
        try {
            server.start();
        } catch (IOException e) {
            throw new IllegalStateException(e);
        }
        return server;
    }
}
