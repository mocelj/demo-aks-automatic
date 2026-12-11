package com.demo.rail.service;

import com.demo.rail.config.AppProperties;
import com.demo.rail.exception.BadRequestException;
import com.demo.rail.exception.ResourceNotFoundException;
import jakarta.annotation.PostConstruct;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HexFormat;
import java.util.Locale;
import java.util.Set;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;
import org.springframework.web.multipart.MultipartFile;

@Service
public class AttachmentStorageService {

    private static final Logger log = LoggerFactory.getLogger(AttachmentStorageService.class);

    private static final Set<String> ALLOWED_EXTENSIONS = Set.of(
            ".pdf", ".txt", ".md", ".json", ".csv", ".png", ".jpg", ".jpeg", ".log", ".xml", ".yaml", ".yml"
    );

    private final Path baseDir;
    private final long maxAttachmentBytes;

    public record StoredFileResult(
            UUID attachmentId,
            String originalName,
            String storedName,
            String contentType,
            long sizeBytes,
            String checksumSha256,
            Path storedPath
    ) {
    }

    public AttachmentStorageService(AppProperties appProperties) {
        this.baseDir = Path.of(appProperties.attachmentsDir()).toAbsolutePath().normalize();
        this.maxAttachmentBytes = appProperties.maxAttachmentBytes();
    }

    @PostConstruct
    public void init() {
        try {
            Files.createDirectories(baseDir);
        } catch (IOException ex) {
            log.warn("Could not initialize attachments directory {} at startup: {}", baseDir, ex.getMessage());
        }
    }

    public Path getBaseDir() {
        return baseDir;
    }

    public boolean checkWritable() {
        try {
            Files.createDirectories(baseDir);
            if (!Files.isDirectory(baseDir) || !Files.isWritable(baseDir)) {
                return false;
            }
            Path probe = baseDir.resolve(".healthcheck-" + UUID.randomUUID() + ".tmp");
            Files.writeString(probe, "ok");
            Files.deleteIfExists(probe);
            return true;
        } catch (IOException ex) {
            return false;
        }
    }

    public String sanitizeFilename(String rawFilename) {
        if (rawFilename == null || rawFilename.isBlank()) {
            throw new BadRequestException("Attachment filename must not be empty.");
        }
        String trimmed = rawFilename.replace('\\', '/');
        int slashIdx = trimmed.lastIndexOf('/');
        String leaf = slashIdx >= 0 ? trimmed.substring(slashIdx + 1) : trimmed;
        if (leaf.isBlank() || leaf.contains("..") || leaf.startsWith(".")) {
            throw new BadRequestException("Invalid attachment filename.");
        }
        String sanitized = leaf.replaceAll("[^A-Za-z0-9._-]", "_");
        if (sanitized.length() > 160) {
            int dot = sanitized.lastIndexOf('.');
            String ext = dot > 0 ? sanitized.substring(dot) : "";
            sanitized = sanitized.substring(0, 160 - ext.length()) + ext;
        }
        int dotIdx = sanitized.lastIndexOf('.');
        String ext = dotIdx >= 0 ? sanitized.substring(dotIdx).toLowerCase(Locale.ROOT) : "";
        if (!ALLOWED_EXTENSIONS.contains(ext)) {
            throw new BadRequestException("Unsupported file extension '" + ext + "'. Allowed: " + ALLOWED_EXTENSIONS);
        }
        return sanitized;
    }

    public StoredFileResult storeFile(MultipartFile file) {
        if (file == null || file.isEmpty()) {
            throw new BadRequestException("Uploaded attachment must not be empty.");
        }
        if (file.getSize() > maxAttachmentBytes) {
            throw new BadRequestException("Attachment exceeds maximum allowed size of " + maxAttachmentBytes + " bytes.");
        }

        String originalName = sanitizeFilename(file.getOriginalFilename());
        String contentType = (file.getContentType() == null || file.getContentType().isBlank())
                ? "application/octet-stream"
                : file.getContentType();

        UUID id = UUID.randomUUID();
        String storedName = id + "_" + originalName;
        Path targetPath = resolveSafePath(storedName);
        Path tempPath = resolveSafePath(".upload-" + id + ".part");

        try {
            Files.createDirectories(baseDir);
            MessageDigest digest = MessageDigest.getInstance("SHA-256");
            long totalBytes = 0L;
            byte[] buffer = new byte[8192];

            try (InputStream in = file.getInputStream();
                 var out = Files.newOutputStream(tempPath)) {
                int read;
                while ((read = in.read(buffer)) != -1) {
                    totalBytes += read;
                    if (totalBytes > maxAttachmentBytes) {
                        throw new BadRequestException("Attachment exceeds maximum allowed size of " + maxAttachmentBytes + " bytes.");
                    }
                    digest.update(buffer, 0, read);
                    out.write(buffer, 0, read);
                }
            }

            if (totalBytes == 0L) {
                throw new BadRequestException("Uploaded attachment must not be empty.");
            }

            try {
                Files.move(tempPath, targetPath, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
            } catch (IOException atomicUnsupported) {
                // SMB / Azure Files mounts may not support ATOMIC_MOVE across all protocol versions
                Files.move(tempPath, targetPath, StandardCopyOption.REPLACE_EXISTING);
            }

            String sha256 = HexFormat.of().formatHex(digest.digest());
            return new StoredFileResult(id, originalName, storedName, contentType, totalBytes, sha256, targetPath);
        } catch (BadRequestException ex) {
            deleteQuietly(tempPath);
            deleteQuietly(targetPath);
            throw ex;
        } catch (IOException | NoSuchAlgorithmException ex) {
            deleteQuietly(tempPath);
            deleteQuietly(targetPath);
            throw new IllegalStateException("Failed to store attachment safely: " + ex.getMessage(), ex);
        }
    }

    public Path resolveExistingAttachment(String storedName) {
        Path path = resolveSafePath(storedName);
        if (!Files.exists(path) || !Files.isRegularFile(path)) {
            throw new ResourceNotFoundException("Stored attachment bytes not found on shared volume.");
        }
        return path;
    }

    public void deleteQuietly(Path path) {
        if (path == null) {
            return;
        }
        try {
            Files.deleteIfExists(path);
        } catch (IOException ex) {
            log.warn("Failed to clean up file {}: {}", path, ex.getMessage());
        }
    }

    private Path resolveSafePath(String filename) {
        Path resolved = baseDir.resolve(filename).normalize();
        if (!resolved.startsWith(baseDir)) {
            throw new BadRequestException("Path traversal detected.");
        }
        return resolved;
    }
}
