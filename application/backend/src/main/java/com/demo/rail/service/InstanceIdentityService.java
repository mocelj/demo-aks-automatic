package com.demo.rail.service;

import com.demo.rail.config.AppProperties;
import com.demo.rail.dto.ApiDtos.InstanceResponse;
import java.time.Duration;
import java.time.Instant;
import java.util.UUID;
import org.springframework.stereotype.Service;

@Service
public class InstanceIdentityService {

    private final AppProperties appProperties;
    private final Instant startTime = Instant.now();
    private final String instanceId = "jvm-" + UUID.randomUUID().toString().substring(0, 8);

    public InstanceIdentityService(AppProperties appProperties) {
        this.appProperties = appProperties;
    }

    public Instant getStartTime() {
        return startTime;
    }

    public String getInstanceId() {
        return instanceId;
    }

    public String getPodName() {
        return appProperties.podName();
    }

    public String getNodeName() {
        return appProperties.nodeName();
    }

    public InstanceResponse getInstanceInfo() {
        long uptimeSeconds = Math.max(0L, Duration.between(startTime, Instant.now()).getSeconds());
        return new InstanceResponse(
                appProperties.podName(),
                appProperties.nodeName(),
                appProperties.version(),
                startTime,
                uptimeSeconds,
                instanceId,
                appProperties.storageMode(),
                "observed"
        );
    }
}
