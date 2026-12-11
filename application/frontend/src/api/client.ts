import type {
  Attachment,
  DemoEvent,
  HealthInfo,
  InstanceInfo,
  Requirement,
} from '../types/api';

const API_BASE = import.meta.env.VITE_API_BASE || '';

async function parseOrThrow<T>(res: Response): Promise<T> {
  if (!res.ok) {
    let message = `HTTP ${res.status}`;
    try {
      const err = await res.json();
      if (err?.message) {
        message = err.message;
      }
    } catch {
      // ignore non-json error body
    }
    throw new Error(message);
  }
  return res.json() as Promise<T>;
}

export async function fetchRequirements(): Promise<Requirement[]> {
  const res = await fetch(`${API_BASE}/api/requirements`);
  return parseOrThrow<Requirement[]>(res);
}

export async function createRequirement(input: {
  id?: string;
  title: string;
  description: string;
  status: string;
  priority: string;
}): Promise<Requirement> {
  const res = await fetch(`${API_BASE}/api/requirements`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(input),
  });
  return parseOrThrow<Requirement>(res);
}

export async function patchRequirement(
  id: string,
  patch: Partial<Pick<Requirement, 'title' | 'description' | 'status' | 'priority'>>
): Promise<Requirement> {
  const res = await fetch(`${API_BASE}/api/requirements/${encodeURIComponent(id)}`, {
    method: 'PATCH',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(patch),
  });
  return parseOrThrow<Requirement>(res);
}

export async function uploadAttachment(requirementId: string, file: File): Promise<Attachment> {
  const form = new FormData();
  form.append('file', file);
  const res = await fetch(
    `${API_BASE}/api/requirements/${encodeURIComponent(requirementId)}/attachments`,
    {
      method: 'POST',
      body: form,
    }
  );
  return parseOrThrow<Attachment>(res);
}

export function getAttachmentDownloadUrl(attachmentId: string): string {
  return `${API_BASE}/api/attachments/${encodeURIComponent(attachmentId)}`;
}

export async function verifyAttachmentSha256(attachmentId: string): Promise<{
  computedSha256: string;
  headerSha256: string | null;
  sizeBytes: number;
}> {
  const res = await fetch(getAttachmentDownloadUrl(attachmentId), { cache: 'no-store' });
  if (!res.ok) {
    throw new Error(`Attachment download failed with HTTP ${res.status}`);
  }
  const buffer = await res.arrayBuffer();
  const digest = await crypto.subtle.digest('SHA-256', buffer);
  const bytes = new Uint8Array(digest);
  const computedSha256 = Array.from(bytes)
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
  return {
    computedSha256,
    headerSha256: res.headers.get('X-Checksum-SHA256'),
    sizeBytes: buffer.byteLength,
  };
}

export async function fetchHealth(): Promise<{ health: HealthInfo; latencyMs: number; statusCode: number }> {
  const t0 = performance.now();
  const res = await fetch(`${API_BASE}/api/health`, { cache: 'no-store' });
  const latencyMs = Math.round(performance.now() - t0);
  const health = await parseOrThrow<HealthInfo>(res);
  return { health, latencyMs, statusCode: res.status };
}

export async function fetchInstance(): Promise<InstanceInfo> {
  const res = await fetch(`${API_BASE}/api/instance`, { cache: 'no-store' });
  return parseOrThrow<InstanceInfo>(res);
}

export async function fetchDemoEvents(limit = 40): Promise<DemoEvent[]> {
  const res = await fetch(`${API_BASE}/api/demo/events?limit=${limit}`, { cache: 'no-store' });
  return parseOrThrow<DemoEvent[]>(res);
}
