package com.demo.rail.repository;

import com.demo.rail.entity.AttachmentEntity;
import java.util.UUID;
import org.springframework.data.jpa.repository.JpaRepository;

public interface AttachmentRepository extends JpaRepository<AttachmentEntity, UUID> {
}
