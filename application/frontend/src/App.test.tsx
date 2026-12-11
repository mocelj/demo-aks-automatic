import { render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { App } from './App';
import { sha256HexFallback } from './api/sha256';

describe('Rail Requirements Manager UI', () => {
  beforeEach(() => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input: RequestInfo | URL) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url.includes('/api/requirements')) {
        return new Response(
          JSON.stringify([
            {
              id: 'RAIL-001',
              title: 'Emergency braking validation',
              description: 'Brake actuation test.',
              status: 'Approved',
              priority: 'Critical',
              createdAt: '2026-12-11T09:00:00Z',
              updatedAt: '2026-12-11T09:00:00Z',
              attachments: [],
            },
          ]),
          { status: 200, headers: { 'Content-Type': 'application/json' } }
        );
      }
      if (url.includes('/api/health')) {
        return new Response(
          JSON.stringify({
            status: 'UP',
            app: 'UP',
            database: { status: 'UP', mode: 'postgres', latencyMs: 2, writable: null, detail: 'ok' },
            fileStorage: { status: 'UP', mode: 'shared-volume', latencyMs: 1, writable: true, detail: 'ok' },
            instance: {
              podName: 'rail-requirements-abc12',
              nodeName: 'aks-default-node01',
              appVersion: '1.0.0',
              startTime: '2026-12-11T09:00:00Z',
              uptimeSeconds: 120,
              instanceId: 'jvm-12345678',
              storageMode: 'postgres',
              metricBasis: 'observed',
            },
            checkedAt: '2026-12-11T09:02:00Z',
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } }
        );
      }
      return new Response(JSON.stringify([]), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      });
    });
  });

  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('renders instance telemetry ribbon and seeded requirement without customer names', async () => {
    render(<App />);

    expect(screen.getByText('Rail Requirements Manager')).toBeInTheDocument();

    await waitFor(() => {
      expect(screen.getAllByText('Emergency braking validation').length).toBeGreaterThan(0);
    });

    await waitFor(() => {
      expect(screen.getAllByText('rail-requirements-abc12').length).toBeGreaterThan(0);
    });
  });

  it('computes exact NIST SHA-256 digest via fallback when crypto.subtle is unavailable', () => {
    const abc = new TextEncoder().encode('abc').buffer;
    expect(sha256HexFallback(abc)).toBe(
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
    );
    const empty = new Uint8Array(0).buffer;
    expect(sha256HexFallback(empty)).toBe(
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'
    );
  });
});
