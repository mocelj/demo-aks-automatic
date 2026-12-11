package com.demo.rail.controller;

import com.demo.rail.dto.ApiDtos.AttachmentResponse;
import com.demo.rail.dto.ApiDtos.CreateRequirementRequest;
import com.demo.rail.dto.ApiDtos.PatchRequirementRequest;
import com.demo.rail.dto.ApiDtos.RequirementResponse;
import com.demo.rail.service.RequirementService;
import com.demo.rail.service.RequirementService.DownloadedAttachment;
import java.util.List;
import java.util.UUID;
import org.springframework.core.io.FileSystemResource;
import org.springframework.core.io.Resource;
import org.springframework.http.ContentDisposition;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PatchMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.multipart.MultipartFile;

@RestController
@RequestMapping("/api")
public class RequirementController {

    private final RequirementService requirementService;

    public RequirementController(RequirementService requirementService) {
        this.requirementService = requirementService;
    }

    @GetMapping("/requirements")
    public List<RequirementResponse> listRequirements() {
        return requirementService.listRequirements();
    }

    @PostMapping("/requirements")
    public ResponseEntity<RequirementResponse> createRequirement(@RequestBody CreateRequirementRequest request) {
        RequirementResponse created = requirementService.createRequirement(request);
        return ResponseEntity.status(HttpStatus.CREATED).body(created);
    }

    @GetMapping("/requirements/{id}")
    public RequirementResponse getRequirement(@PathVariable String id) {
        return requirementService.getRequirement(id);
    }

    @PatchMapping("/requirements/{id}")
    public RequirementResponse patchRequirement(
            @PathVariable String id,
            @RequestBody PatchRequirementRequest request
    ) {
        return requirementService.patchRequirement(id, request);
    }

    @PostMapping(value = "/requirements/{id}/attachments", consumes = MediaType.MULTIPART_FORM_DATA_VALUE)
    public ResponseEntity<AttachmentResponse> uploadAttachment(
            @PathVariable String id,
            @RequestParam("file") MultipartFile file
    ) {
        AttachmentResponse saved = requirementService.addAttachment(id, file);
        return ResponseEntity.status(HttpStatus.CREATED)
                .header("X-Checksum-SHA256", saved.checksumSha256())
                .body(saved);
    }

    @GetMapping("/attachments/{id}")
    public ResponseEntity<Resource> downloadAttachment(@PathVariable UUID id) {
        DownloadedAttachment download = requirementService.getAttachmentForDownload(id);
        MediaType mediaType;
        try {
            mediaType = MediaType.parseMediaType(download.metadata().getContentType());
        } catch (Exception ex) {
            mediaType = MediaType.APPLICATION_OCTET_STREAM;
        }

        ContentDisposition disposition = ContentDisposition.attachment()
                .filename(download.metadata().getOriginalName())
                .build();

        return ResponseEntity.ok()
                .contentType(mediaType)
                .contentLength(download.metadata().getSizeBytes())
                .header(HttpHeaders.CONTENT_DISPOSITION, disposition.toString())
                .header("X-Checksum-SHA256", download.metadata().getChecksumSha256())
                .body(new FileSystemResource(download.path()));
    }
}
