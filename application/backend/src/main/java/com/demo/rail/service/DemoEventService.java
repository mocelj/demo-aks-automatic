package com.demo.rail.service;

import com.demo.rail.dto.ApiDtos.DemoEventResponse;
import com.demo.rail.entity.DemoEventEntity;
import com.demo.rail.repository.DemoEventRepository;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentLinkedDeque;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.data.domain.PageRequest;
import org.springframework.stereotype.Service;

@Service
public class DemoEventService {

    private static final Logger log = LoggerFactory.getLogger(DemoEventService.class);
    private static final int MAX_MEMORY_EVENTS = 200;

    private final DemoEventRepository demoEventRepository;
    private final InstanceIdentityService instanceIdentityService;
    private final ConcurrentLinkedDeque<DemoEventResponse> memoryEvents = new ConcurrentLinkedDeque<>();

    public DemoEventService(DemoEventRepository demoEventRepository, InstanceIdentityService instanceIdentityService) {
        this.demoEventRepository = demoEventRepository;
        this.instanceIdentityService = instanceIdentityService;
    }

    public void recordEvent(String eventType, String summary) {
        UUID id = UUID.randomUUID();
        Instant now = Instant.now();
        DemoEventResponse localEvent = new DemoEventResponse(
                id,
                eventType,
                summary,
                instanceIdentityService.getPodName(),
                instanceIdentityService.getNodeName(),
                instanceIdentityService.getInstanceId(),
                now,
                "observed"
        );
        memoryEvents.addFirst(localEvent);
        while (memoryEvents.size() > MAX_MEMORY_EVENTS) {
            memoryEvents.pollLast();
        }

        try {
            demoEventRepository.save(new DemoEventEntity(
                    id,
                    eventType,
                    summary,
                    instanceIdentityService.getPodName(),
                    instanceIdentityService.getNodeName(),
                    instanceIdentityService.getInstanceId(),
                    now
            ));
        } catch (Exception ex) {
            log.warn("Unable to persist demo event {} to database; kept in local ring buffer: {}", eventType, ex.getMessage());
        }
    }

    public List<DemoEventResponse> getRecentEvents(int requestedLimit) {
        int limit = Math.max(1, Math.min(200, requestedLimit));
        Map<UUID, DemoEventResponse> merged = new LinkedHashMap<>();

        try {
            List<DemoEventEntity> dbEvents = demoEventRepository.findAllByOrderByCreatedAtDesc(PageRequest.of(0, limit));
            for (DemoEventEntity entity : dbEvents) {
                merged.put(entity.getId(), new DemoEventResponse(
                        entity.getId(),
                        entity.getEventType(),
                        entity.getSummary(),
                        entity.getPodName(),
                        entity.getNodeName(),
                        entity.getInstanceId(),
                        entity.getCreatedAt(),
                        "observed"
                ));
            }
        } catch (Exception ex) {
            log.warn("Database unavailable while reading demo events; returning local ring buffer: {}", ex.getMessage());
        }

        for (DemoEventResponse memEvent : memoryEvents) {
            merged.putIfAbsent(memEvent.id(), memEvent);
        }

        List<DemoEventResponse> sorted = new ArrayList<>(merged.values());
        sorted.sort(Comparator.comparing(DemoEventResponse::createdAt).reversed());
        return sorted.size() <= limit ? sorted : sorted.subList(0, limit);
    }
}
