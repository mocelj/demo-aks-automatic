package com.demo.rail.repository;

import com.demo.rail.entity.RequirementEntity;
import java.util.List;
import java.util.Optional;
import org.springframework.data.jpa.repository.EntityGraph;
import org.springframework.data.jpa.repository.JpaRepository;

public interface RequirementRepository extends JpaRepository<RequirementEntity, String> {

    @EntityGraph(attributePaths = "attachments")
    List<RequirementEntity> findAllByOrderByIdAsc();

    @EntityGraph(attributePaths = "attachments")
    Optional<RequirementEntity> findWithAttachmentsById(String id);
}
