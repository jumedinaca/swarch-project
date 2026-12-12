package com.geopicto.gateway.discovery;

import org.springframework.cloud.loadbalancer.core.ServiceInstanceListSupplier;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.context.annotation.Bean;

/**
 * Lista de instancias que usa el LoadBalancer para cada lb://servicio:
 * Consul -> ultima lista conocida -> cache (spring.cloud.loadbalancer.cache).
 *
 * No lleva @Configuration a proposito: Spring Cloud crea un contexto hijo por
 * servicio con esta clase. Si el component scan la encontrara, intentaria crear
 * el bean en el contexto principal, donde no hay servicio, y no arrancaria.
 */
class InstanceListConfiguration {

    @Bean
    ServiceInstanceListSupplier serviceInstanceListSupplier(ConfigurableApplicationContext context) {
        return ServiceInstanceListSupplier.builder()
                .withDiscoveryClient()
                .with((ctx, delegate) -> new LastKnownInstancesSupplier(delegate))
                .withCaching()
                .build(context);
    }
}
