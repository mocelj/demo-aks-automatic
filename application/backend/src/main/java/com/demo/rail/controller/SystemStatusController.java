package com.demo.rail.controller;

import com.demo.rail.config.AppProperties;
import com.demo.rail.dto.ApiDtos.ComponentHealth;
import com.demo.rail.dto.ApiDtos.DemoEventResponse;
import com.demo.rail.dto.ApiDtos.HealthResponse;
import com.demo.rail.dto.ApiDtos.InstanceResponse;
import com.demo.rail.service.AttachmentStorageService;
import com.demo.rail.service.DemoEventService;
import com.demo.rail.service.InstanceIdentityService;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.time.Instant;
import java.util.List;
import javax.sql.DataSource;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/api")
public class SystemStatusController {

    private final InstanceIdentityService instanceIdentityService;
    private final AttachmentStorageService attachmentStorageService;
    private final DemoEventService demoEventService;
    private final DataSource dataSource;
    private final AppProperties appProperties;

    public SystemStatusController(
            InstanceIdentityService instanceIdentityService,
            AttachmentStorageService attachmentStorageService,
            DemoEventService demoEventService,
            DataSource dataSource,
            AppProperties appProperties
    ) {
        this.instanceIdentityService = instanceIdentityService;
        this.attachmentStorageService = attachmentStorageService;
        this.demoEventService = demoEventService;
        this.dataSource = dataSource;
        this.appProperties = appProperties;
    }

    @GetMapping("/instance")
    public InstanceResponse getInstance() {
        return instanceIdentityService.getInstanceInfo();
    }

    @GetMapping("/health")
    public HealthResponse getHealth() {
        ComponentHealth dbHealth = checkDatabase();
        ComponentHealth storageHealth = checkFileStorage();
        String overall = ("UP".equals(dbHealth.status()) && "UP".equals(storageHealth.status()))
                ? "UP"
                : "DEGRADED";

        return new HealthResponse(
                overall,
                "UP",
                dbHealth,
                storageHealth,
                instanceIdentityService.getInstanceInfo(),
                Instant.now()
        );
    }

    @GetMapping("/demo/events")
    public List<DemoEventResponse> getDemoEvents(
            @RequestParam(name = "limit", defaultValue = "50") int limit
    ) {
        return demoEventService.getRecentEvents(limit);
    }

    private ComponentHealth checkDatabase() {
        long start = System.nanoTime();
        try (Connection conn = dataSource.getConnection()) {
            boolean valid = conn.isValid(2);
            String serverEndpoint = null;
            String serverStartedAt = null;
            if (valid && "postgres".equalsIgnoreCase(appProperties.storageMode())) {
                try (PreparedStatement ps = conn.prepareStatement(
                        "SELECT host(inet_server_addr()), to_char(pg_postmaster_start_time() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')");
                     ResultSet rs = ps.executeQuery()) {
                    if (rs.next()) {
                        serverEndpoint = rs.getString(1);
                        serverStartedAt = rs.getString(2);
                    }
                } catch (Exception ignored) {
                    // Fallback gracefully on non-PostgreSQL drivers (e.g. H2)
                }
            }
            long latencyMs = Math.max(0L, (System.nanoTime() - start) / 1_000_000L);
            return new ComponentHealth(
                    valid ? "UP" : "DOWN",
                    appProperties.storageMode(),
                    latencyMs,
                    null,
                    valid ? "Observed JDBC validation succeeded" : "JDBC connection validation returned false",
                    serverEndpoint,
                    serverStartedAt
            );
        } catch (Exception ex) {
            long latencyMs = Math.max(0L, (System.nanoTime() - start) / 1_000_000L);
            return new ComponentHealth(
                    "DOWN",
                    appProperties.storageMode(),
                    latencyMs,
                    null,
                    "Database connectivity check failed",
                    null,
                    null
            );
        }
    }

    private ComponentHealth checkFileStorage() {
        long start = System.nanoTime();
        boolean writable = attachmentStorageService.checkWritable();
        long latencyMs = Math.max(0L, (System.nanoTime() - start) / 1_000_000L);
        return new ComponentHealth(
                writable ? "UP" : "DOWN",
                "shared-volume",
                latencyMs,
                writable,
                writable ? "Observed write/delete probe succeeded" : "Attachment volume is not writable",
                null,
                null
        );
    }
}
