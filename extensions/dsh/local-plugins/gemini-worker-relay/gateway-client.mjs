/**
 * Zero-dependency loopback HTTP client for local `gemini-worker-gateway`.
 *
 * Security invariants:
 * - Loopback-only (`127.0.0.1` or `::1`), redirects disabled (`redirect: 'error'`).
 * - Fail-closed API key loading from `0600` key file (`~/.config/gemini-worker/local-gateway.key` by default).
 * - Never prints, logs, or embeds raw API keys or `Authorization` headers in errors.
 * - Never exposes `clear_blocker` and never auto-resends `unconfirmed` jobs.
 */
import { randomUUID } from 'node:crypto';
import { readFileSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

export const DEFAULT_GATEWAY_URL = 'http://127.0.0.1:18489';
export const DEFAULT_GATEWAY_KEY_REL_PATH = join('.config', 'gemini-worker', 'local-gateway.key');
export const TERMINAL_STATES = new Set(['done', 'error', 'canceled', 'unconfirmed']);

const LOOPBACK_HOSTS = new Set(['127.0.0.1', '::1', '[::1]']);
const BEARER_RE = /\bBearer\s+[^\s"',;]+/gi;
const TOKEN_PREFIX_RE = /\b(?:gw|sk)_[A-Za-z0-9._-]{8,}\b/g;

export function redactSecrets(text, secret = '') {
  let out = typeof text === 'string' ? text : String(text ?? '');
  if (secret && secret.length > 0) {
    out = out.split(secret).join('[REDACTED]');
  }
  out = out.replace(BEARER_RE, 'Bearer [REDACTED]');
  out = out.replace(TOKEN_PREFIX_RE, '[REDACTED]');
  return out;
}

export class GatewayClientError extends Error {
  constructor(code, message, { status = 0, jobId = '', details = null, secret = '' } = {}) {
    super(redactSecrets(message, secret));
    this.name = 'GatewayClientError';
    this.code = code;
    this.status = status;
    this.jobId = jobId || '';
    this.details = details;
  }
}

function expandHomePath(rawPath) {
  if (rawPath === '~') return homedir();
  if (rawPath.startsWith('~/')) return join(homedir(), rawPath.slice(2));
  return rawPath;
}

/** Validates that a gateway URL targets loopback (`127.0.0.1` or `::1`) without embedded credentials. */
export function validateLoopbackBaseUrl(rawUrl) {
  const candidate = typeof rawUrl === 'string' ? rawUrl.trim() : '';
  if (!candidate) {
    throw new GatewayClientError('invalid_gateway_url', 'Gateway base URL must be non-empty.');
  }
  let parsed;
  try {
    parsed = new URL(candidate);
  } catch {
    throw new GatewayClientError(
      'invalid_gateway_url',
      `Invalid gateway URL "${candidate}". Expected http://127.0.0.1:<port> or http://[::1]:<port>.`,
    );
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw new GatewayClientError(
      'invalid_gateway_url',
      `Unsupported gateway URL scheme "${parsed.protocol}". Only http:// or https:// on loopback is allowed.`,
    );
  }
  if (parsed.username || parsed.password) {
    throw new GatewayClientError(
      'invalid_gateway_url',
      'Gateway URL must not contain embedded credentials.',
    );
  }
  const host = parsed.hostname.toLowerCase();
  if (!LOOPBACK_HOSTS.has(host)) {
    throw new GatewayClientError(
      'non_loopback_url',
      `Gateway URL host "${parsed.hostname}" is rejected; only loopback (127.0.0.1 or ::1) is permitted.`,
    );
  }
  return parsed.origin;
}

export function resolveGatewayUrl(options = {}) {
  const explicit = typeof options.gatewayUrl === 'string' ? options.gatewayUrl.trim() : '';
  if (explicit) return validateLoopbackBaseUrl(explicit);
  const envUrl =
    typeof process.env.GEMINI_WORKER_GATEWAY_URL === 'string'
      ? process.env.GEMINI_WORKER_GATEWAY_URL.trim()
      : '';
  if (envUrl) return validateLoopbackBaseUrl(envUrl);
  return validateLoopbackBaseUrl(DEFAULT_GATEWAY_URL);
}

export function resolveGatewayKeyFile(options = {}) {
  const explicit =
    typeof options.gatewayKeyFile === 'string' && options.gatewayKeyFile.trim()
      ? options.gatewayKeyFile.trim()
      : typeof options.keyFile === 'string' && options.keyFile.trim()
        ? options.keyFile.trim()
        : '';
  if (explicit) return expandHomePath(explicit);
  const envPath =
    typeof process.env.GEMINI_WORKER_GATEWAY_KEY_FILE === 'string'
      ? process.env.GEMINI_WORKER_GATEWAY_KEY_FILE.trim()
      : '';
  if (envPath) return expandHomePath(envPath);
  return join(homedir(), DEFAULT_GATEWAY_KEY_REL_PATH);
}

/**
 * Fail-closed API key reader matching `gemini-worker-gateway job` CLI security rules:
 * requires an existing regular file with `0600` (no group/other bits) and non-empty key line.
 */
export function readGatewayApiKey(options = {}) {
  const keyPath = resolveGatewayKeyFile(options);
  let st;
  try {
    st = statSync(keyPath);
  } catch (err) {
    if (err && err.code === 'ENOENT') {
      throw new GatewayClientError(
        'missing_gateway_key',
        `Missing gateway API key file at "${keyPath}". Create a 0600 key file (chmod 600) or configure gatewayKeyFile / GEMINI_WORKER_GATEWAY_KEY_FILE.`,
      );
    }
    throw new GatewayClientError(
      'unreadable_gateway_key',
      `Failed to stat gateway API key file "${keyPath}": ${err?.code || err?.message || 'unknown error'}`,
    );
  }
  if (!st.isFile()) {
    throw new GatewayClientError(
      'invalid_gateway_key',
      `Gateway API key path "${keyPath}" must be a regular file.`,
    );
  }
  const perm = st.mode & 0o777;
  if ((perm & 0o077) !== 0) {
    const oct = perm.toString(8).padStart(4, '0');
    throw new GatewayClientError(
      'insecure_key_permissions',
      `Gateway API key file "${keyPath}" has insecure permissions ${oct}; restrict to 0600 (chmod 600).`,
    );
  }
  let raw;
  try {
    raw = readFileSync(keyPath, 'utf8');
  } catch (err) {
    throw new GatewayClientError(
      'unreadable_gateway_key',
      `Failed to read gateway API key file "${keyPath}": ${err?.code || err?.message || 'unknown error'}`,
    );
  }
  const firstLine = raw
    .split(/\r?\n/)
    .map((line) => line.trim())
    .find((line) => line.length > 0);
  if (!firstLine) {
    throw new GatewayClientError(
      'empty_gateway_key',
      `Gateway API key file "${keyPath}" is empty.`,
    );
  }
  return { apiKey: firstLine, keyPath };
}

export function formatProvenanceBadge({ mode = 'task', model = 'default', jobId = '' } = {}) {
  const safeMode = typeof mode === 'string' && mode.trim() ? mode.trim() : 'task';
  const safeModel = typeof model === 'string' && model.trim() ? model.trim() : 'default';
  const rawId = typeof jobId === 'string' && jobId.trim() ? jobId.trim() : 'unknown';
  const shortId = rawId.slice(0, 8);
  return `\u27e8Gemini\u00b7${safeMode}\u00b7${safeModel}\u00b7job:${shortId}\u27e9`;
}

function clampInt(val, min, max, fallback) {
  const n = Number(val);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.trunc(n)));
}

function sleep(ms, signal) {
  if (ms <= 0) return Promise.resolve();
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new GatewayClientError('aborted', 'Gateway request aborted.'));
      return;
    }
    const timer = setTimeout(() => {
      if (signal) signal.removeEventListener('abort', onAbort);
      resolve();
    }, ms);
    const onAbort = () => {
      clearTimeout(timer);
      reject(new GatewayClientError('aborted', 'Gateway request aborted.'));
    };
    if (signal) signal.addEventListener('abort', onAbort, { once: true });
  });
}

function createRequestSignal(timeoutMs, externalSignal) {
  const controller = new AbortController();
  let timedOut = false;
  let timer = null;
  const onExternalAbort = () => controller.abort();
  if (externalSignal) {
    if (externalSignal.aborted) {
      controller.abort();
    } else {
      externalSignal.addEventListener('abort', onExternalAbort, { once: true });
    }
  }
  if (timeoutMs > 0) {
    timer = setTimeout(() => {
      timedOut = true;
      controller.abort();
    }, timeoutMs);
  }
  return {
    signal: controller.signal,
    wasTimedOut: () => timedOut,
    cleanup: () => {
      if (timer) clearTimeout(timer);
      if (externalSignal) externalSignal.removeEventListener('abort', onExternalAbort);
    },
  };
}

export function createGatewayClient(options = {}) {
  const baseUrl = resolveGatewayUrl(options);
  const fetchImpl = options.fetchImpl || globalThis.fetch;
  if (typeof fetchImpl !== 'function') {
    throw new GatewayClientError('missing_fetch', 'Node.js global fetch API is required.');
  }
  const log = typeof options.logger === 'function' ? options.logger : null;

  function safeLog(msg, secret = '') {
    if (log) log(redactSecrets(msg, secret));
  }

  async function request(method, path, { body, auth = true, timeoutMs = 60000, signal, jobId = '' } = {}) {
    let apiKey = '';
    if (auth) {
      ({ apiKey } = readGatewayApiKey(options));
    }

    const headers = { Accept: 'application/json' };
    if (auth) {
      headers.Authorization = `Bearer ${apiKey}`;
    }
    let payloadStr;
    if (body !== undefined) {
      headers['Content-Type'] = 'application/json';
      payloadStr = JSON.stringify(body);
    }

    const reqSignal = createRequestSignal(timeoutMs, signal);
    const url = `${baseUrl}${path}`;
    safeLog(`gateway ${method} ${path}`, apiKey);

    try {
      const resp = await fetchImpl(url, {
        method,
        headers,
        body: payloadStr,
        redirect: 'error',
        signal: reqSignal.signal,
      });

      const rawText = await resp.text();
      let parsed = null;
      if (rawText.trim()) {
        try {
          parsed = JSON.parse(rawText);
        } catch {
          parsed = null;
        }
      }

      if (!resp.ok) {
        const errObj = parsed && typeof parsed === 'object' ? parsed.error : null;
        const code =
          (errObj && typeof errObj.code === 'string' && errObj.code) ||
          `http_${resp.status}`;
        const msg =
          (errObj && typeof errObj.message === 'string' && errObj.message) ||
          `Gateway returned HTTP ${resp.status} for ${method} ${path}`;
        const respJobId =
          (errObj && typeof errObj.x_job_id === 'string' && errObj.x_job_id) ||
          resp.headers?.get?.('x-gemini-job-id') ||
          jobId;
        throw new GatewayClientError(code, msg, {
          status: resp.status,
          jobId: respJobId,
          details: errObj ? { type: errObj.type, code: errObj.code, param: errObj.param } : null,
          secret: apiKey,
        });
      }

      if (parsed === null) {
        throw new GatewayClientError(
          'invalid_gateway_response',
          `Gateway returned non-JSON response for ${method} ${path}.`,
          { status: resp.status, jobId, secret: apiKey },
        );
      }
      return parsed;
    } catch (err) {
      if (err instanceof GatewayClientError) throw err;
      if (reqSignal.wasTimedOut()) {
        throw new GatewayClientError(
          'timeout',
          `Gateway HTTP request timed out after ${timeoutMs}ms (${method} ${path}).`,
          { jobId, secret: apiKey },
        );
      }
      if (signal?.aborted) {
        throw new GatewayClientError('aborted', `Gateway HTTP request aborted (${method} ${path}).`, {
          jobId,
          secret: apiKey,
        });
      }
      throw new GatewayClientError(
        'gateway_unreachable',
        `Gateway HTTP request failed (${method} ${path}): ${err?.message || String(err)}`,
        { jobId, secret: apiKey },
      );
    } finally {
      reqSignal.cleanup();
    }
  }

  async function healthz({ timeoutMs = 5000, signal } = {}) {
    return request('GET', '/healthz', { auth: false, timeoutMs, signal });
  }

  function applyCallbackFields(body, callback, noCallback) {
    const hasCallback = callback !== undefined && callback !== null;
    if (hasCallback && noCallback === true) {
      throw new GatewayClientError(
        'invalid_parameter',
        'Parameters "callback" and "noCallback: true" are mutually exclusive.',
      );
    }
    if (hasCallback) {
      body.callback = callback;
    } else if (noCallback !== false) {
      body.no_callback = true;
    }
  }

  async function submitJob({
    mode = 'task',
    prompt,
    project,
    model,
    thinking,
    requestId,
    timeout,
    dryRun = false,
    callback,
    noCallback,
    signal,
  } = {}) {
    const cleanedPrompt = typeof prompt === 'string' ? prompt.trim() : '';
    if (!cleanedPrompt) {
      throw new GatewayClientError('invalid_prompt', 'Parameter "prompt" must be non-empty.');
    }
    const body = {
      mode,
      prompt: cleanedPrompt,
      request_id: (typeof requestId === 'string' && requestId.trim()) || randomUUID(),
    };
    if (typeof project === 'string' && project.trim()) body.project = project.trim();
    if (typeof model === 'string' && model.trim()) body.model = model.trim();
    if (typeof thinking === 'string' && thinking.trim()) body.thinking = thinking.trim();
    if (Number.isInteger(timeout) && timeout >= 30 && timeout <= 3600) body.timeout = timeout;
    if (dryRun) body.dry_run = true;
    applyCallbackFields(body, callback, noCallback);

    return request('POST', '/v1/jobs', { body, timeoutMs: 30000, signal });
  }

  async function followupJob(
    parentJobId,
    { prompt, requestId, timeout, dryRun = false, callback, noCallback, signal } = {},
  ) {
    const parentId = typeof parentJobId === 'string' ? parentJobId.trim() : '';
    if (!parentId) {
      throw new GatewayClientError('invalid_job_id', 'Parameter "parentJobId" is required.');
    }
    const cleanedPrompt = typeof prompt === 'string' ? prompt.trim() : '';
    if (!cleanedPrompt) {
      throw new GatewayClientError('invalid_prompt', 'Parameter "prompt" must be non-empty.');
    }
    const body = {
      prompt: cleanedPrompt,
      request_id: (typeof requestId === 'string' && requestId.trim()) || randomUUID(),
    };
    if (Number.isInteger(timeout) && timeout >= 30 && timeout <= 3600) body.timeout = timeout;
    if (dryRun) body.dry_run = true;
    applyCallbackFields(body, callback, noCallback);

    return request('POST', `/v1/jobs/${encodeURIComponent(parentId)}/followup`, {
      body,
      timeoutMs: 30000,
      signal,
      jobId: parentId,
    });
  }

  async function getJobStatus(jobId, { waitSeconds = 0, signal } = {}) {
    const id = typeof jobId === 'string' ? jobId.trim() : '';
    if (!id) {
      throw new GatewayClientError('invalid_job_id', 'Parameter "jobId" is required.');
    }
    const wait = clampInt(waitSeconds, 0, 45, 0);
    const query = wait > 0 ? `?wait_seconds=${wait}` : '';
    const timeoutMs = Math.max(15000, (wait + 15) * 1000);
    return request('GET', `/v1/jobs/${encodeURIComponent(id)}${query}`, {
      timeoutMs,
      signal,
      jobId: id,
    });
  }

  async function listJobs({ state = '', limit = 20, all = false, signal } = {}) {
    const params = new URLSearchParams();
    params.set('limit', String(clampInt(limit, 1, 100, 20)));
    if (typeof state === 'string' && state.trim()) params.set('state', state.trim());
    if (all) params.set('all', 'true');
    return request('GET', `/v1/jobs?${params.toString()}`, { timeoutMs: 15000, signal });
  }

  async function cancelJob(jobId, { force = false, signal } = {}) {
    const id = typeof jobId === 'string' ? jobId.trim() : '';
    if (!id) {
      throw new GatewayClientError('invalid_job_id', 'Parameter "jobId" is required.');
    }
    const body = force ? { force: true } : {};
    return request('POST', `/v1/jobs/${encodeURIComponent(id)}/cancel`, {
      body,
      timeoutMs: 20000,
      signal,
      jobId: id,
    });
  }

  async function recoverJob(jobId, { allowSwitch = true, waitSeconds = 25, signal } = {}) {
    const id = typeof jobId === 'string' ? jobId.trim() : '';
    if (!id) {
      throw new GatewayClientError('invalid_job_id', 'Parameter "jobId" is required.');
    }
    const wait = clampInt(waitSeconds, 0, 45, 25);
    const timeoutMs = Math.max(20000, (wait + 15) * 1000);
    return request('POST', `/v1/jobs/${encodeURIComponent(id)}/recover`, {
      body: { allow_switch: Boolean(allowSwitch), wait_seconds: wait },
      timeoutMs,
      signal,
      jobId: id,
    });
  }

  async function answerQuestion(
    jobId,
    { choice, text, dismiss = false, expectedQuestionSha256, waitSeconds = 18, signal } = {},
  ) {
    const id = typeof jobId === 'string' ? jobId.trim() : '';
    if (!id) {
      throw new GatewayClientError('invalid_job_id', 'Parameter "jobId" is required.');
    }
    const body = { wait_seconds: clampInt(waitSeconds, 1, 45, 18) };
    if (choice !== undefined && choice !== null) body.choice = choice;
    if (typeof text === 'string' && text.trim()) body.text = text.trim();
    if (dismiss) body.dismiss = true;
    if (typeof expectedQuestionSha256 === 'string' && expectedQuestionSha256.trim()) {
      body.expected_question_sha256 = expectedQuestionSha256.trim();
    }
    const timeoutMs = Math.max(20000, (body.wait_seconds + 15) * 1000);
    return request('POST', `/v1/jobs/${encodeURIComponent(id)}/answer`, {
      body,
      timeoutMs,
      signal,
      jobId: id,
    });
  }

  function shouldStopWaiting(job) {
    if (!job || typeof job !== 'object') return false;
    if (TERMINAL_STATES.has(job.state)) return true;
    if (job.awaiting_question === true || job.awaiting_approval === true) return true;
    if (typeof job.blocked_reason === 'string' && job.blocked_reason.trim() !== '') return true;
    return false;
  }

  async function waitForJob(
    jobId,
    { waitSeconds = 30, maxDurationMs = 600000, pollIntervalMs = 200, signal } = {},
  ) {
    const id = typeof jobId === 'string' ? jobId.trim() : '';
    if (!id) {
      throw new GatewayClientError('invalid_job_id', 'Parameter "jobId" is required.');
    }
    const deadline = Date.now() + Math.max(100, maxDurationMs);
    const maxWait = clampInt(waitSeconds, 0, 45, 30);

    while (true) {
      const remainingMs = deadline - Date.now();
      if (remainingMs <= 0) {
        throw new GatewayClientError(
          'timeout',
          `Timed out waiting for Gemini Worker job "${id}" after ${maxDurationMs}ms.`,
          { jobId: id },
        );
      }
      const stepWait = Math.min(maxWait, Math.max(0, Math.floor(remainingMs / 1000)));
      const job = await getJobStatus(id, { waitSeconds: stepWait, signal });
      if (shouldStopWaiting(job)) {
        return job;
      }
      const postRemaining = deadline - Date.now();
      if (postRemaining <= 0) {
        throw new GatewayClientError(
          'timeout',
          `Timed out waiting for Gemini Worker job "${id}" after ${maxDurationMs}ms.`,
          { jobId: id },
        );
      }
      await sleep(Math.min(pollIntervalMs, postRemaining), signal);
    }
  }

  /**
   * End-to-end single relay turn over the local HTTP gateway:
   * submit/followup -> bounded long-poll wait -> provenance badge formatting.
   * Never auto-resends `unconfirmed` jobs and never invokes `clear_blocker`.
   */
  async function runRelayTurn({
    mode = 'task',
    prompt,
    project,
    model,
    thinking,
    lastJobId = '',
    requestId,
    timeout,
    callback,
    noCallback,
    waitSeconds = 30,
    maxDurationMs = 600000,
    pollIntervalMs = 200,
    signal,
  } = {}) {
    const parentId = typeof lastJobId === 'string' ? lastJobId.trim() : '';
    const initial = parentId
      ? await followupJob(parentId, { prompt, requestId, timeout, callback, noCallback, signal })
      : await submitJob({ mode, prompt, project, model, thinking, requestId, timeout, callback, noCallback, signal });

    const jobId = initial?.job_id || '';
    const finalJob = shouldStopWaiting(initial)
      ? initial
      : await waitForJob(jobId, { waitSeconds, maxDurationMs, pollIntervalMs, signal });

    const effectiveMode = finalJob?.mode || mode || 'task';
    const effectiveModel = finalJob?.actual_model || finalJob?.model || model || 'default';
    const badge = formatProvenanceBadge({
      mode: effectiveMode,
      model: effectiveModel,
      jobId: finalJob?.job_id || jobId,
    });

    const out = {
      ...finalJob,
      badge,
      auto_resent: false,
    };

    if (finalJob?.state === 'unconfirmed') {
      out.requires_recover = true;
    }
    if (typeof finalJob?.blocked_reason === 'string' && finalJob.blocked_reason.trim() !== '') {
      out.blocked = true;
    }
    if (finalJob?.state === 'done') {
      const answerText = typeof finalJob.answer === 'string' ? finalJob.answer : '';
      out.formatted_answer = answerText ? `${badge}\n${answerText}` : badge;
    }
    return out;
  }

  return {
    baseUrl,
    healthz,
    submitJob,
    followupJob,
    getJobStatus,
    listJobs,
    cancelJob,
    recoverJob,
    answerQuestion,
    waitForJob,
    runRelayTurn,
  };
}
