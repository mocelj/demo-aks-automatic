package com.demo.rail.dto;

import java.time.Instant;
import java.util.List;
import java.util.UUID;

public final class ApiDtos {

    private ApiDtos() {
    }

    public record AttachmentResponse(
            UUID id,
            String requirementId,
            String originalName,
            String contentType,
            long sizeBytes,
            String checksumSha256,
            Instant createdAt
    ) {
    }

    public record RequirementResponse(
            String id,
            String title,
            String description,
            String status,
            String priority,
            Instant createdAt,
            Instant updatedAt,
            List<AttachmentResponse> attachments
    ) {
    }

    public record CreateRequirementRequest(
            String id,
            String title,
            String description,
            String status,
            String priority
    ) {
    }

    public record PatchRequirementRequest(
            String title,
            String description,
            String status,
            String priority
    ) {
    }

    public record InstanceResponse(
            String podName,
            String nodeName,
            String appVersion,
            Instant startTime,
            long uptimeSeconds,
            String instanceId,
            String storageMode,
            String metricBasis
    ) {
    }

    public record ComponentHealth(
            String status,
            String mode,
            Long latencyMs,
            Boolean writable,
            String detail,
            String serverEndpoint,
            String serverStartedAt
    ) {
    }

    public record HealthResponse(
            String status,
            String app,
            ComponentHealth database,
            ComponentHealth fileStorage,
            InstanceResponse instance,
            Instant checkedAt
    ) {
    }

    public record DemoEventResponse(
            UUID id,
            String eventType,
            String summary,
            String podName,
            String nodeName,
            String instanceId,
            Instant createdAt,
            String metricBasis
    ) {
    }

    public record ErrorResponse(
            String error,
            String message,
            Instant timestamp,
            String respondingPod
    ) {
    }
}
