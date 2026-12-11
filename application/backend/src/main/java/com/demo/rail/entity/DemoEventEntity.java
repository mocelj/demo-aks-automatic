package com.demo.rail.entity;

import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.Id;
import jakarta.persistence.Table;
import java.time.Instant;
import java.util.UUID;

@Entity
@Table(name = "demo_events")
public class DemoEventEntity {

    @Id
    @Column(name = "id", nullable = false)
    private UUID id;

    @Column(name = "event_type", nullable = false, length = 64)
    private String eventType;

    @Column(name = "summary", nullable = false, length = 500)
    private String summary;

    @Column(name = "pod_name", nullable = false, length = 128)
    private String podName;

    @Column(name = "node_name", nullable = false, length = 128)
    private String nodeName;

    @Column(name = "instance_id", nullable = false, length = 64)
    private String instanceId;

    @Column(name = "created_at", nullable = false)
    private Instant createdAt;

    public DemoEventEntity() {
    }

    public DemoEventEntity(UUID id, String eventType, String summary, String podName, String nodeName, String instanceId, Instant createdAt) {
        this.id = id;
        this.eventType = eventType;
        this.summary = summary;
        this.podName = podName;
        this.nodeName = nodeName;
        this.instanceId = instanceId;
        this.createdAt = createdAt;
    }

    public UUID getId() {
        return id;
    }

    public String getEventType() {
        return eventType;
    }

    public String getSummary() {
        return summary;
    }

    public String getPodName() {
        return podName;
    }

    public String getNodeName() {
        return nodeName;
    }

    public String getInstanceId() {
        return instanceId;
    }

    public Instant getCreatedAt() {
        return createdAt;
    }
}
