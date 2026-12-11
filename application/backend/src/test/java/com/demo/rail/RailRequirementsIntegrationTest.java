package com.demo.rail;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.multipart;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.patch;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.util.HexFormat;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.http.MediaType;
import org.springframework.mock.web.MockMultipartFile;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.MvcResult;

@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("inmemory")
class RailRequirementsIntegrationTest {

    @TempDir
    static Path tempAttachmentsDir;

    @DynamicPropertySource
    static void registerProperties(DynamicPropertyRegistry registry) {
        registry.add("app.attachments-dir", () -> tempAttachmentsDir.toString());
        registry.add("app.pod-name", () -> "rail-requirements-test-pod");
        registry.add("app.node-name", () -> "aks-userpool-test-node");
    }

    @Autowired
    private MockMvc mockMvc;

    @Autowired
    private ObjectMapper objectMapper;

    @Test
    void seedsBaselineRequirementsAndExposesInstanceAndHealth() throws Exception {
        mockMvc.perform(get("/api/requirements"))
                .andExpect(status().isOk())
                .andExpect(header().string("X-Responding-Pod", "rail-requirements-test-pod"))
                .andExpect(jsonPath("$.length()").value(org.hamcrest.Matchers.greaterThanOrEqualTo(4)))
                .andExpect(jsonPath("$[0].id").value("RAIL-001"))
                .andExpect(jsonPath("$[0].title").value("Emergency braking validation"))
                .andExpect(jsonPath("$[1].id").value("RAIL-002"))
                .andExpect(jsonPath("$[2].id").value("RAIL-003"))
                .andExpect(jsonPath("$[3].id").value("RAIL-004"));

        mockMvc.perform(get("/api/instance"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.podName").value("rail-requirements-test-pod"))
                .andExpect(jsonPath("$.nodeName").value("aks-userpool-test-node"))
                .andExpect(jsonPath("$.metricBasis").value("observed"));

        mockMvc.perform(get("/api/health"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.status").value("UP"))
                .andExpect(jsonPath("$.database.status").value("UP"))
                .andExpect(jsonPath("$.fileStorage.status").value("UP"));

        mockMvc.perform(get("/actuator/health/liveness"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.status").value("UP"));

        mockMvc.perform(get("/actuator/health/readiness"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.status").value("UP"));
    }

    @Test
    void createsPatchesRequirementAndPreservesAttachmentSha256() throws Exception {
        String createJson = """
                {
                  "id": "RAIL-005",
                  "title": "Wayside transponder packet integrity",
                  "description": "Verify telegram CRC-32 validation under electromagnetic interference.",
                  "status": "Open",
                  "priority": "High"
                }
                """;

        mockMvc.perform(post("/api/requirements")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content(createJson))
                .andExpect(status().isCreated())
                .andExpect(jsonPath("$.id").value("RAIL-005"))
                .andExpect(jsonPath("$.status").value("Open"));

        mockMvc.perform(patch("/api/requirements/RAIL-005")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"status\":\"Approved\",\"priority\":\"Critical\"}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.status").value("Approved"))
                .andExpect(jsonPath("$.priority").value("Critical"));

        byte[] payload = "Brake curve test specification rev 4.2\nDeceleration >= 1.15 m/s^2\n".getBytes(StandardCharsets.UTF_8);
        String expectedSha256 = HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(payload));

        MockMultipartFile file = new MockMultipartFile(
                "file",
                "../brake-curve-spec.txt",
                "text/plain",
                payload
        );

        MvcResult uploadResult = mockMvc.perform(multipart("/api/requirements/RAIL-005/attachments").file(file))
                .andExpect(status().isCreated())
                .andExpect(header().string("X-Checksum-SHA256", expectedSha256))
                .andExpect(jsonPath("$.originalName").value("brake-curve-spec.txt"))
                .andExpect(jsonPath("$.checksumSha256").value(expectedSha256))
                .andReturn();

        JsonNode uploaded = objectMapper.readTree(uploadResult.getResponse().getContentAsString());
        String attachmentId = uploaded.get("id").asText();

        MvcResult downloadResult = mockMvc.perform(get("/api/attachments/" + attachmentId))
                .andExpect(status().isOk())
                .andExpect(header().string("X-Checksum-SHA256", expectedSha256))
                .andReturn();

        assertThat(downloadResult.getResponse().getContentAsByteArray()).isEqualTo(payload);
    }

    @Test
    void rejectsDisallowedAttachmentExtensionAndRecordsEvents() throws Exception {
        MockMultipartFile badFile = new MockMultipartFile(
                "file",
                "exploit.exe",
                "application/octet-stream",
                new byte[]{1, 2, 3}
        );

        mockMvc.perform(multipart("/api/requirements/RAIL-001/attachments").file(badFile))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.error").value("BAD_REQUEST"));

        mockMvc.perform(get("/api/demo/events"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.length()").value(org.hamcrest.Matchers.greaterThan(0)));
    }
}
