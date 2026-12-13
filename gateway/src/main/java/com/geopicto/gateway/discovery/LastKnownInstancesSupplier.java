package com.geopicto.gateway.discovery;

import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.cloud.client.ServiceInstance;
import org.springframework.cloud.loadbalancer.core.DelegatingServiceInstanceListSupplier;
import org.springframework.cloud.loadbalancer.core.ServiceInstanceListSupplier;

import reactor.core.publisher.Flux;

/**
 * Conserva la ultima lista de instancias no vacia de un servicio. Cuando Consul
 * no responde, el cliente de descubrimiento devuelve una lista vacia y, al
 * vencer la cache del LoadBalancer (5 s), todas las rutas responderian 503
 * aunque los servicios esten sanos. Con esto el gateway sigue enrutando a las
 * ultimas instancias conocidas mientras el registro se recupera.
 */
class LastKnownInstancesSupplier extends DelegatingServiceInstanceListSupplier {

    private static final Logger log = LoggerFactory.getLogger(LastKnownInstancesSupplier.class);

    private volatile List<ServiceInstance> lastKnown = List.of();

    LastKnownInstancesSupplier(ServiceInstanceListSupplier delegate) {
        super(delegate);
    }

    @Override
    public Flux<List<ServiceInstance>> get() {
        return delegate.get().map(this::orLastKnown);
    }

    private List<ServiceInstance> orLastKnown(List<ServiceInstance> instances) {
        if (!instances.isEmpty()) {
            lastKnown = List.copyOf(instances);
            return instances;
        }
        if (!lastKnown.isEmpty()) {
            log.warn("Sin instancias de {} en el registro; se usan las ultimas {} conocidas",
                    getServiceId(), lastKnown.size());
        }
        return lastKnown;
    }
}
