package com.geopicto.gateway.discovery;

import org.springframework.cloud.loadbalancer.annotation.LoadBalancerClients;
import org.springframework.context.annotation.Configuration;

/** Aplica {@link InstanceListConfiguration} a todos los lb://servicio. */
@Configuration(proxyBeanMethods = false)
@LoadBalancerClients(defaultConfiguration = InstanceListConfiguration.class)
class DiscoveryConfiguration {
}
