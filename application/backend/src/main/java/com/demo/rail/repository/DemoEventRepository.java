package com.demo.rail.repository;

import com.demo.rail.entity.DemoEventEntity;
import java.util.List;
import java.util.UUID;
import org.springframework.data.domain.Pageable;
import org.springframework.data.jpa.repository.JpaRepository;

public interface DemoEventRepository extends JpaRepository<DemoEventEntity, UUID> {

    List<DemoEventEntity> findAllByOrderByCreatedAtDesc(Pageable pageable);
}
