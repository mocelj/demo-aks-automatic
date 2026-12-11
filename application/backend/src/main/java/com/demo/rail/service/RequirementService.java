package com.demo.rail.service;

import com.demo.rail.dto.ApiDtos.AttachmentResponse;
import com.demo.rail.dto.ApiDtos.CreateRequirementRequest;
import com.demo.rail.dto.ApiDtos.PatchRequirementRequest;
import com.demo.rail.dto.ApiDtos.RequirementResponse;
import com.demo.rail.entity.AttachmentEntity;
import com.demo.rail.entity.RequirementEntity;
import com.demo.rail.exception.BadRequestException;
import com.demo.rail.exception.ResourceNotFoundException;
import com.demo.rail.repository.AttachmentRepository;
import com.demo.rail.repository.RequirementRepository;
import com.demo.rail.service.AttachmentStorageService.StoredFileResult;
import java.nio.file.Path;
import java.time.Instant;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import java.util.regex.Pattern;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.multipart.MultipartFile;

@Service
public class RequirementService {

    private static final Set<String> VALID_STATUSES = Set.of("Open", "In Review", "Approved", "Verified", "Deferred");
    private static final Set<String> VALID_PRIORITIES = Set.of("Critical", "High", "Medium", "Low");
    private static final Pattern ID_PATTERN = Pattern.compile("^[A-Z]{2,10}-[0-9]{3,6}$");

    private final RequirementRepository requirementRepository;
    private final AttachmentRepository attachmentRepository;
    private final AttachmentStorageService attachmentStorageService;
    private final DemoEventService demoEventService;

    public record DownloadedAttachment(AttachmentEntity metadata, Path path) {
    }

    public RequirementService(
            RequirementRepository requirementRepository,
            AttachmentRepository attachmentRepository,
            AttachmentStorageService attachmentStorageService,
            DemoEventService demoEventService
    ) {
        this.requirementRepository = requirementRepository;
        this.attachmentRepository = attachmentRepository;
        this.attachmentStorageService = attachmentStorageService;
        this.demoEventService = demoEventService;
    }

    @Transactional(readOnly = true)
    public List<RequirementResponse> listRequirements() {
        return requirementRepository.findAllByOrderByIdAsc()
                .stream()
                .map(this::toResponse)
                .toList();
    }

    @Transactional(readOnly = true)
    public RequirementResponse getRequirement(String id) {
        RequirementEntity entity = requirementRepository.findWithAttachmentsById(id)
                .orElseThrow(() -> new ResourceNotFoundException("Requirement '" + id + "' not found."));
        return toResponse(entity);
    }

    @Transactional
    public RequirementResponse createRequirement(CreateRequirementRequest request) {
        if (request == null || request.title() == null || request.title().isBlank()) {
            throw new BadRequestException("Requirement title is required.");
        }
        String status = (request.status() == null || request.status().isBlank()) ? "Open" : request.status().trim();
        String priority = (request.priority() == null || request.priority().isBlank()) ? "Medium" : request.priority().trim();
        validateStatusAndPriority(status, priority);

        String id = (request.id() == null || request.id().isBlank())
                ? generateNextId()
                : request.id().trim().toUpperCase();
        if (!ID_PATTERN.matcher(id).matches()) {
            throw new BadRequestException("Requirement ID must match format like RAIL-005.");
        }
        if (requirementRepository.existsById(id)) {
            throw new BadRequestException("Requirement '" + id + "' already exists.");
        }

        String title = request.title().trim();
        if (title.length() > 200) {
            throw new BadRequestException("Requirement title must be 200 characters or fewer.");
        }
        String description = request.description() == null ? "" : request.description().trim();
        Instant now = Instant.now();

        RequirementEntity saved = requirementRepository.save(new RequirementEntity(
                id,
                title,
                description,
                status,
                priority,
                now,
                now
        ));

        demoEventService.recordEvent("REQUIREMENT_CREATED", "Created requirement " + id + " (" + title + ")");
        return toResponse(saved);
    }

    @Transactional
    public RequirementResponse patchRequirement(String id, PatchRequirementRequest request) {
        if (request == null) {
            throw new BadRequestException("Patch payload is required.");
        }
        RequirementEntity entity = requirementRepository.findWithAttachmentsById(id)
                .orElseThrow(() -> new ResourceNotFoundException("Requirement '" + id + "' not found."));

        if (request.title() != null) {
            String title = request.title().trim();
            if (title.isBlank() || title.length() > 200) {
                throw new BadRequestException("Requirement title must be non-empty and up to 200 characters.");
            }
            entity.setTitle(title);
        }
        if (request.description() != null) {
            entity.setDescription(request.description().trim());
        }
        if (request.status() != null) {
            String status = request.status().trim();
            if (!VALID_STATUSES.contains(status)) {
                throw new BadRequestException("Invalid status '" + status + "'. Allowed: " + VALID_STATUSES);
            }
            entity.setStatus(status);
        }
        if (request.priority() != null) {
            String priority = request.priority().trim();
            if (!VALID_PRIORITIES.contains(priority)) {
                throw new BadRequestException("Invalid priority '" + priority + "'. Allowed: " + VALID_PRIORITIES);
            }
            entity.setPriority(priority);
        }

        entity.setUpdatedAt(Instant.now());
        RequirementEntity saved = requirementRepository.save(entity);
        demoEventService.recordEvent(
                "REQUIREMENT_UPDATED",
                "Updated " + id + " [status=" + saved.getStatus() + ", priority=" + saved.getPriority() + "]"
        );
        return toResponse(saved);
    }

    @Transactional
    public AttachmentResponse addAttachment(String requirementId, MultipartFile file) {
        RequirementEntity requirement = requirementRepository.findById(requirementId)
                .orElseThrow(() -> new ResourceNotFoundException("Requirement '" + requirementId + "' not found."));

        StoredFileResult stored = attachmentStorageService.storeFile(file);
        try {
            AttachmentEntity attachment = new AttachmentEntity(
                    stored.attachmentId(),
                    requirement,
                    stored.originalName(),
                    stored.storedName(),
                    stored.contentType(),
                    stored.sizeBytes(),
                    stored.checksumSha256(),
                    Instant.now()
            );
            AttachmentEntity saved = attachmentRepository.saveAndFlush(attachment);
            requirement.setUpdatedAt(Instant.now());
            requirementRepository.save(requirement);

            demoEventService.recordEvent(
                    "ATTACHMENT_UPLOADED",
                    "Uploaded '" + saved.getOriginalName() + "' (" + saved.getSizeBytes() + " B, sha256="
                            + saved.getChecksumSha256().substring(0, 12) + "...) to " + requirementId
            );
            return toAttachmentResponse(saved);
        } catch (RuntimeException ex) {
            attachmentStorageService.deleteQuietly(stored.storedPath());
            throw ex;
        }
    }

    @Transactional(readOnly = true)
    public DownloadedAttachment getAttachmentForDownload(UUID attachmentId) {
        AttachmentEntity entity = attachmentRepository.findById(attachmentId)
                .orElseThrow(() -> new ResourceNotFoundException("Attachment '" + attachmentId + "' not found."));
        Path path = attachmentStorageService.resolveExistingAttachment(entity.getStoredName());
        return new DownloadedAttachment(entity, path);
    }

    private void validateStatusAndPriority(String status, String priority) {
        if (!VALID_STATUSES.contains(status)) {
            throw new BadRequestException("Invalid status '" + status + "'. Allowed: " + VALID_STATUSES);
        }
        if (!VALID_PRIORITIES.contains(priority)) {
            throw new BadRequestException("Invalid priority '" + priority + "'. Allowed: " + VALID_PRIORITIES);
        }
    }

    private String generateNextId() {
        int maxNum = requirementRepository.findAll().stream()
                .map(RequirementEntity::getId)
                .filter(id -> id.startsWith("RAIL-"))
                .mapToInt(id -> {
                    try {
                        return Integer.parseInt(id.substring("RAIL-".length()));
                    } catch (NumberFormatException ex) {
                        return 0;
                    }
                })
                .max()
                .orElse(0);
        return String.format("RAIL-%03d", maxNum + 1);
    }

    private RequirementResponse toResponse(RequirementEntity entity) {
        List<AttachmentResponse> attachments = entity.getAttachments() == null
                ? List.of()
                : entity.getAttachments().stream().map(this::toAttachmentResponse).toList();
        return new RequirementResponse(
                entity.getId(),
                entity.getTitle(),
                entity.getDescription(),
                entity.getStatus(),
                entity.getPriority(),
                entity.getCreatedAt(),
                entity.getUpdatedAt(),
                attachments
        );
    }

    private AttachmentResponse toAttachmentResponse(AttachmentEntity entity) {
        return new AttachmentResponse(
                entity.getId(),
                entity.getRequirement().getId(),
                entity.getOriginalName(),
                entity.getContentType(),
                entity.getSizeBytes(),
                entity.getChecksumSha256(),
                entity.getCreatedAt()
        );
    }
}
