package com.demo.rail.config;

import org.springframework.boot.context.properties.ConfigurationProperties;

@ConfigurationProperties(prefix = "app")
public record AppProperties(
        String version,
        String podName,
        String nodeName,
        String storageMode,
        String attachmentsDir,
        long maxAttachmentBytes
) {
}
