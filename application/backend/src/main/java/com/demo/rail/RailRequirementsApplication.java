package com.demo.rail;

import java.security.Security;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.context.properties.ConfigurationPropertiesScan;

@SpringBootApplication
@ConfigurationPropertiesScan
public class RailRequirementsApplication {

    public static void main(String[] args) {
        // Keep JVM DNS cache short so Private DNS A-record updates during
        // Zone-Redundant PostgreSQL failover are picked up within <=5 seconds.
        Security.setProperty("networkaddress.cache.ttl", "5");
        Security.setProperty("networkaddress.cache.negative.ttl", "1");
        SpringApplication.run(RailRequirementsApplication.class, args);
    }
}
