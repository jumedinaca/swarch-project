package com.geopicto.gateway.resilience;

import java.time.Duration;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.TimeoutException;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.cloud.gateway.support.ServerWebExchangeUtils;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.client.HttpStatusCodeException;
import org.springframework.web.server.ServerWebExchange;

import io.github.resilience4j.circuitbreaker.CallNotPermittedException;
import io.github.resilience4j.circuitbreaker.CircuitBreaker;
import io.github.resilience4j.circuitbreaker.CircuitBreakerRegistry;
import reactor.core.publisher.Mono;

/**
 * Fallback del Circuit Breaker Pattern (P4, Rel 4).
 *
 * <p>Cada ruta critica declara {@code fallbackUri: forward:/fallback/<disyuntor>}.
 * Cuando su disyuntor esta OPEN, o la llamada falla (servicio caido, sin
 * instancias en Consul, 502/503/504) o supera el TimeLimiter, el gateway
 * reenvia la peticion aqui en vez de esperar al servicio. La respuesta se arma
 * en memoria, sin E/S, asi que con el disyuntor abierto el fallo es inmediato.
 *
 * <p>Siempre se responde {@code 503 Service Unavailable} con {@code Retry-After}
 * y un cuerpo con {@code degraded: true}. No se inventan datos (p. ej. una lista
 * vacia de mensajes): los frontends tratan el 503 como error, muestran el
 * {@code message} y conservan lo que ya tenian en pantalla. Las escrituras no se
 * aplican: el cliente puede reintentar pasado {@code Retry-After}.
 */
@RestController
public class FallbackController {

    /** Nombre legible de cada disyuntor, para el mensaje que ve el usuario. */
    private static final Map<String, String> SERVICES = Map.of(
            "messages-nearby", "los mensajes cercanos",
            "messages-create", "la publicación de mensajes",
            "network-graphql", "la red de amigos",
            "profiles", "los perfiles",
            "rating", "las calificaciones",
            "reputation", "la reputación");

    private final CircuitBreakerRegistry registry;
    private final long retryAfterSeconds;

    public FallbackController(
            CircuitBreakerRegistry registry,
            @Value("${resilience4j.circuitbreaker.configs.default.wait-duration-in-open-state:10s}") Duration openWait) {
        this.registry = registry;
        this.retryAfterSeconds = Math.max(1, openWait.toSeconds());
    }

    @RequestMapping("/fallback/{name}")
    public Mono<ResponseEntity<Map<String, Object>>> fallback(@PathVariable String name, ServerWebExchange exchange) {
        Throwable cause = exchange.getAttribute(ServerWebExchangeUtils.CIRCUITBREAKER_EXECUTION_EXCEPTION_ATTR);
        String reason = reason(cause);
        String state = state(name);
        String service = SERVICES.getOrDefault(name, "el servicio");

        Map<String, Object> body = new LinkedHashMap<>();
        body.put("success", false);
        body.put("error", "service_unavailable");
        body.put("message", "En este momento no está disponible " + service
                + ". Intenta de nuevo en unos segundos.");
        body.put("degraded", true);
        body.put("circuitBreaker", name);
        body.put("state", state);
        body.put("reason", reason);

        return Mono.just(ResponseEntity.status(HttpStatus.SERVICE_UNAVAILABLE)
                .contentType(MediaType.APPLICATION_JSON)
                .header(HttpHeaders.RETRY_AFTER, Long.toString(retryAfterSeconds))
                .header("X-Circuit-Breaker", name)
                .header("X-Circuit-Breaker-State", state)
                .body(body));
    }

    private String state(String name) {
        // find() no crea disyuntores: un nombre desconocido no ensucia el registro.
        return registry.find(name)
                .map(CircuitBreaker::getState)
                .map(Enum::name)
                .orElse("UNKNOWN");
    }

    /** Por que no se llamo (o fallo) el servicio. */
    static String reason(Throwable cause) {
        if (cause == null) {
            return "unavailable";
        }
        if (cause instanceof CallNotPermittedException) {
            return "circuit_open";
        }
        if (cause instanceof TimeoutException) {
            return "timeout";
        }
        // El filtro lanza CircuitBreakerStatusCodeException (subclase de
        // HttpStatusCodeException) cuando el servicio responde 502/503/504.
        if (cause instanceof HttpStatusCodeException) {
            return "upstream_error";
        }
        return "unavailable";
    }
}
