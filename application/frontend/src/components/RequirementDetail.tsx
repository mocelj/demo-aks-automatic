import { useState } from 'react';
import {
  getAttachmentDownloadUrl,
  patchRequirement,
  uploadAttachment,
  verifyAttachmentSha256,
} from '../api/client';
import type { Requirement } from '../types/api';

interface Props {
  requirement: Requirement;
  onUpdated: (updated: Requirement) => void;
  onRefreshRequested: () => Promise<void>;
}

const STATUSES: Requirement['status'][] = ['Open', 'In Review', 'Approved', 'Verified', 'Deferred'];
const PRIORITIES: Requirement['priority'][] = ['Critical', 'High', 'Medium', 'Low'];

export function RequirementDetail({ requirement, onUpdated, onRefreshRequested }: Props) {
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [verifyState, setVerifyState] = useState<Record<string, string>>({});

  const handleStatusChange = async (newStatus: Requirement['status']) => {
    setBusy(true);
    setError(null);
    setMessage(null);
    try {
      const updated = await patchRequirement(requirement.id, { status: newStatus });
      onUpdated(updated);
      setMessage(`Updated ${requirement.id} status to ${newStatus}.`);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Update failed');
    } finally {
      setBusy(false);
    }
  };

  const handlePriorityChange = async (newPriority: Requirement['priority']) => {
    setBusy(true);
    setError(null);
    setMessage(null);
    try {
      const updated = await patchRequirement(requirement.id, { priority: newPriority });
      onUpdated(updated);
      setMessage(`Updated ${requirement.id} priority to ${newPriority}.`);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Update failed');
    } finally {
      setBusy(false);
    }
  };

  const handleFileUpload = async (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (!file) return;
    setBusy(true);
    setError(null);
    setMessage(null);
    try {
      const uploaded = await uploadAttachment(requirement.id, file);
      await onRefreshRequested();
      setMessage(
        `Uploaded ${uploaded.originalName} (${uploaded.sizeBytes} B) — SHA-256: ${uploaded.checksumSha256.slice(0, 16)}...`
      );
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Attachment upload failed');
    } finally {
      e.target.value = '';
      setBusy(false);
    }
  };

  const handleVerifyChecksum = async (attachmentId: string, expectedSha256: string) => {
    setVerifyState((prev) => ({ ...prev, [attachmentId]: 'Verifying...' }));
    try {
      const res = await verifyAttachmentSha256(attachmentId);
      const match = res.computedSha256.toLowerCase() === expectedSha256.toLowerCase();
      setVerifyState((prev) => ({
        ...prev,
        [attachmentId]: match
          ? `MATCH (${res.computedSha256.slice(0, 12)}..., ${res.sizeBytes} B)`
          : `MISMATCH! Got ${res.computedSha256.slice(0, 12)}...`,
      }));
    } catch (err) {
      setVerifyState((prev) => ({
        ...prev,
        [attachmentId]: `ERROR: ${err instanceof Error ? err.message : 'Download failed'}`,
      }));
    }
  };

  return (
    <div className="card">
      <div className="card-header">
        <div>
          <span className="mono badge badge-info">{requirement.id}</span>
          <h2 className="card-title" style={{ marginTop: '6px' }}>
            {requirement.title}
          </h2>
        </div>
      </div>

      <p style={{ marginTop: 0, fontSize: '0.9rem' }}>{requirement.description || 'No description provided.'}</p>

      <div className="form-grid">
        <div>
          <label className="muted" htmlFor="detail-status">
            Lifecycle Status
          </label>
          <select
            id="detail-status"
            className="select"
            value={requirement.status}
            disabled={busy}
            onChange={(e) => handleStatusChange(e.target.value as Requirement['status'])}
          >
            {STATUSES.map((s) => (
              <option key={s} value={s}>
                {s}
              </option>
            ))}
          </select>
        </div>
        <div>
          <label className="muted" htmlFor="detail-priority">
            Safety / Delivery Priority
          </label>
          <select
            id="detail-priority"
            className="select"
            value={requirement.priority}
            disabled={busy}
            onChange={(e) => handlePriorityChange(e.target.value as Requirement['priority'])}
          >
            {PRIORITIES.map((p) => (
              <option key={p} value={p}>
                {p}
              </option>
            ))}
          </select>
        </div>
      </div>

      {message && (
        <div className="badge badge-ok" style={{ marginBottom: '10px' }}>
          {message}
        </div>
      )}
      {error && (
        <div className="badge badge-err" style={{ marginBottom: '10px' }}>
          {error}
        </div>
      )}

      <hr style={{ borderColor: 'var(--border)', margin: '14px 0' }} />

      <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: '10px' }}>
        <h3 style={{ margin: 0, fontSize: '0.94rem' }}>
          Persisted Evidence Attachments ({requirement.attachments.length})
        </h3>
        <label className="btn" style={{ cursor: busy ? 'not-allowed' : 'pointer' }}>
          Upload Attachment
          <input
            type="file"
            accept=".pdf,.txt,.md,.json,.csv,.png,.jpg,.jpeg,.log,.xml,.yaml,.yml"
            style={{ display: 'none' }}
            disabled={busy}
            onChange={handleFileUpload}
          />
        </label>
      </div>

      {requirement.attachments.length === 0 ? (
        <div className="muted">
          No attachments uploaded yet. Upload a specification or test log (.txt, .pdf, .md, .json, .csv) to verify RWX
          Azure Files persistence across pod replacement.
        </div>
      ) : (
        <div style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
          {requirement.attachments.map((att) => (
            <div key={att.id} className="event-item">
              <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: '8px' }}>
                <strong>{att.originalName}</strong>
                <span className="muted">{att.sizeBytes} bytes</span>
              </div>
              <div className="mono muted" style={{ fontSize: '0.74rem', marginTop: '4px', wordBreak: 'break-all' }}>
                SHA-256: {att.checksumSha256}
              </div>
              <div style={{ display: 'flex', gap: '8px', alignItems: 'center', marginTop: '8px', flexWrap: 'wrap' }}>
                <a
                  className="btn btn-secondary"
                  style={{ textDecoration: 'none' }}
                  href={getAttachmentDownloadUrl(att.id)}
                  download={att.originalName}
                >
                  Download
                </a>
                <button
                  type="button"
                  className="btn btn-secondary"
                  onClick={() => handleVerifyChecksum(att.id, att.checksumSha256)}
                >
                  Verify SHA-256 Now
                </button>
                {verifyState[att.id] && (
                  <span
                    className={`badge ${
                      verifyState[att.id].startsWith('MATCH')
                        ? 'badge-ok'
                        : verifyState[att.id].startsWith('Verifying')
                          ? 'badge-info'
                          : 'badge-err'
                    }`}
                  >
                    {verifyState[att.id]}
                  </span>
                )}
              </div>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}
