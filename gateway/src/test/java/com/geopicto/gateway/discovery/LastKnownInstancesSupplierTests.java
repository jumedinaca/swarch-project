package com.geopicto.gateway.discovery;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

import java.util.List;

import org.junit.jupiter.api.Test;
import org.springframework.cloud.client.DefaultServiceInstance;
import org.springframework.cloud.client.ServiceInstance;
import org.springframework.cloud.loadbalancer.core.ServiceInstanceListSupplier;

import reactor.core.publisher.Flux;

class LastKnownInstancesSupplierTests {

    private final ServiceInstance first = new DefaultServiceInstance("auth-1", "auth", "a", 8080, false);
    private final ServiceInstance second = new DefaultServiceInstance("auth-2", "auth", "b", 8080, false);
    private final ServiceInstanceListSupplier registry = mock(ServiceInstanceListSupplier.class);
    private final LastKnownInstancesSupplier supplier = new LastKnownInstancesSupplier(registry);

    @Test
    void keepsLastKnownInstancesWhenRegistryReturnsNone() {
        when(registry.get()).thenReturn(Flux.just(List.of(first, second)), Flux.just(List.of()));

        assertThat(supplier.get().blockFirst()).containsExactly(first, second);
        assertThat(supplier.get().blockFirst()).containsExactly(first, second);
    }

    @Test
    void dropsInstanceRemovedFromRegistry() {
        when(registry.get()).thenReturn(Flux.just(List.of(first, second)), Flux.just(List.of(first)),
                Flux.just(List.of()));

        supplier.get().blockFirst();
        assertThat(supplier.get().blockFirst()).containsExactly(first);
        assertThat(supplier.get().blockFirst()).containsExactly(first);
    }

    @Test
    void staysEmptyWhenServiceWasNeverSeen() {
        when(registry.get()).thenReturn(Flux.just(List.of()));

        assertThat(supplier.get().blockFirst()).isEmpty();
    }
}
