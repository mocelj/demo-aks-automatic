CREATE TABLE IF NOT EXISTS requirements (
    id VARCHAR(32) PRIMARY KEY,
    title VARCHAR(200) NOT NULL,
    description TEXT NOT NULL,
    status VARCHAR(32) NOT NULL,
    priority VARCHAR(32) NOT NULL,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL,
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL
);

CREATE TABLE IF NOT EXISTS attachments (
    id UUID PRIMARY KEY,
    requirement_id VARCHAR(32) NOT NULL,
    original_name VARCHAR(255) NOT NULL,
    stored_name VARCHAR(255) NOT NULL,
    content_type VARCHAR(128) NOT NULL,
    size_bytes BIGINT NOT NULL,
    checksum_sha256 VARCHAR(64) NOT NULL,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL,
    CONSTRAINT fk_attachments_requirement
        FOREIGN KEY (requirement_id) REFERENCES requirements (id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_attachments_requirement_id ON attachments (requirement_id);

CREATE TABLE IF NOT EXISTS demo_events (
    id UUID PRIMARY KEY,
    event_type VARCHAR(64) NOT NULL,
    summary VARCHAR(500) NOT NULL,
    pod_name VARCHAR(128) NOT NULL,
    node_name VARCHAR(128) NOT NULL,
    instance_id VARCHAR(64) NOT NULL,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_demo_events_created_at ON demo_events (created_at DESC);
