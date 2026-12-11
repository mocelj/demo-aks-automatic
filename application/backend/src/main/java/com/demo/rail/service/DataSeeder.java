package com.demo.rail.service;

import com.demo.rail.entity.RequirementEntity;
import com.demo.rail.repository.RequirementRepository;
import java.time.Instant;
import java.util.List;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.context.event.ApplicationReadyEvent;
import org.springframework.context.event.EventListener;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

@Component
public class DataSeeder {

    private static final Logger log = LoggerFactory.getLogger(DataSeeder.class);

    private record SeedItem(String id, String title, String description, String status, String priority) {
    }

    private static final List<SeedItem> SEED_REQUIREMENTS = List.of(
            new SeedItem(
                    "RAIL-001",
                    "Emergency braking validation",
                    "Emergency service brake actuation must achieve full deceleration curve compliance within 350 ms of safety loop trip across wet and dry rail profiles.",
                    "Approved",
                    "Critical"
            ),
            new SeedItem(
                    "RAIL-002",
                    "Signalling interface compatibility",
                    "Onboard wayside signalling telemetry gateway must maintain backward-compatible frame validation and deterministic failover across redundant transceivers.",
                    "In Review",
                    "High"
            ),
            new SeedItem(
                    "RAIL-003",
                    "Train control system redundancy",
                    "Automatic train protection supervision modules must operate in dual-channel configuration with sub-second switchover and persisted diagnostic audit trails.",
                    "Open",
                    "Critical"
            ),
            new SeedItem(
                    "RAIL-004",
                    "Passenger information availability",
                    "Station and onboard passenger advisory displays must retain last verified schedule state and recover feed synchronization automatically after transient link loss.",
                    "Approved",
                    "Medium"
            )
    );

    private final RequirementRepository requirementRepository;
    private final DemoEventService demoEventService;
    private final InstanceIdentityService instanceIdentityService;
    private final TransactionTemplate transactionTemplate;

    public DataSeeder(
            RequirementRepository requirementRepository,
            DemoEventService demoEventService,
            InstanceIdentityService instanceIdentityService,
            TransactionTemplate transactionTemplate
    ) {
        this.requirementRepository = requirementRepository;
        this.demoEventService = demoEventService;
        this.instanceIdentityService = instanceIdentityService;
        this.transactionTemplate = transactionTemplate;
    }

    @EventListener(ApplicationReadyEvent.class)
    public void onApplicationReady() {
        try {
            Integer insertedCount = transactionTemplate.execute(status -> {
                int inserted = 0;
                Instant now = Instant.now();
                for (SeedItem item : SEED_REQUIREMENTS) {
                    if (!requirementRepository.existsById(item.id())) {
                        requirementRepository.save(new RequirementEntity(
                                item.id(),
                                item.title(),
                                item.description(),
                                item.status(),
                                item.priority(),
                                now,
                                now
                        ));
                        inserted++;
                    }
                }
                return inserted;
            });
            if (insertedCount != null && insertedCount > 0) {
                log.info("Seeded {} missing baseline rail requirements.", insertedCount);
            }
        } catch (Exception ex) {
            log.warn("Skipping startup requirement seed check (database not yet reachable): {}", ex.getMessage());
        }

        demoEventService.recordEvent(
                "INSTANCE_STARTED",
                "Backend JVM ready on pod=" + instanceIdentityService.getPodName()
                        + " node=" + instanceIdentityService.getNodeName()
                        + " instance=" + instanceIdentityService.getInstanceId()
        );
    }
}
