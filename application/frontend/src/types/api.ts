export interface Attachment {
  id: string;
  requirementId: string;
  originalName: string;
  contentType: string;
  sizeBytes: number;
  checksumSha256: string;
  createdAt: string;
}

export interface Requirement {
  id: string;
  title: string;
  description: string;
  status: 'Open' | 'In Review' | 'Approved' | 'Verified' | 'Deferred';
  priority: 'Critical' | 'High' | 'Medium' | 'Low';
  createdAt: string;
  updatedAt: string;
  attachments: Attachment[];
}

export interface InstanceInfo {
  podName: string;
  nodeName: string;
  appVersion: string;
  startTime: string;
  uptimeSeconds: number;
  instanceId: string;
  storageMode: string;
  metricBasis: string;
}

export interface ComponentHealth {
  status: 'UP' | 'DOWN';
  mode: string;
  latencyMs: number | null;
  writable: boolean | null;
  detail: string;
  serverEndpoint?: string | null;
  serverStartedAt?: string | null;
}

export interface HealthInfo {
  status: 'UP' | 'DEGRADED' | 'DOWN';
  app: string;
  database: ComponentHealth;
  fileStorage: ComponentHealth;
  instance: InstanceInfo;
  checkedAt: string;
}

export interface DemoEvent {
  id: string;
  eventType: string;
  summary: string;
  podName: string;
  nodeName: string;
  instanceId: string;
  createdAt: string;
  metricBasis: string;
}

export interface ProbeSample {
  timestamp: string;
  ok: boolean;
  statusCode: number;
  latencyMs: number;
  podName: string;
  nodeName: string;
  instanceId: string;
  error?: string;
}
