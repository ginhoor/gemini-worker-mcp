import assert from 'node:assert/strict';
import { chmodSync, mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

import {
  GatewayClientError,
  createGatewayClient,
  formatProvenanceBadge,
  readGatewayApiKey,
  redactSecrets,
  validateLoopbackBaseUrl,
} from './gateway-client.mjs';
import { apply, name as pluginName } from './index.mjs';
import {
  buildRelayRuntimeContext,
  executeRelayCommand,
  executeRelayOffCommand,
  normalizeSessionKey,
  parseRelayCommandArgs,
  resolveExactSessionKeyFromAgent,
} from './relay-core.mjs';

const TEST_SECRET = 'gw_test_super_secret_token_987654321';

function createTempKeyFile(dir, content = `${TEST_SECRET}\n`, mode = 0o600) {
  const keyPath = join(dir, 'local-gateway.key');
  writeFileSync(keyPath, content, { mode });
  chmodSync(keyPath, mode);
  return keyPath;
}

async function startMockGateway(handler) {
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const rawBody = Buffer.concat(chunks).toString('utf8');
      let jsonBody = null;
      if (rawBody.trim()) {
        try {
          jsonBody = JSON.parse(rawBody);
        } catch {
          jsonBody = null;
        }
      }
      handler(req, res, jsonBody, rawBody);
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const addr = server.address();
  return {
    baseUrl: `http://127.0.0.1:${addr.port}`,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

function sendJson(res, status, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
  });
  res.end(body);
}

test('normalizeSessionKey matches Swift RelayStore semantics', () => {
  assert.equal(normalizeSessionKey('Conv_123-ABC'), 'conv_123-abc');
  assert.equal(normalizeSessionKey('  '), 'default');
  const hashed = normalizeSessionKey('weird/path/with spaces');
  assert.match(hashed, /^s_[0-9a-f]{32}$/);
  assert.equal(hashed, normalizeSessionKey('weird/path/with spaces'));
});

test('buildRelayRuntimeContext enforces exact session ID match with zero default fallback, badge watermark, and zero MCP refs', () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-relay-test-'));
  try {
    const relaysDir = join(dir, 'relays');
    mkdirSync(relaysDir, { recursive: true });

    // Seed relays/default.json enabled=true to prove unmatched or missing session IDs NEVER fall back to default.
    writeFileSync(
      join(relaysDir, 'default.json'),
      JSON.stringify({
        session_key: 'default',
        relay_enabled: true,
        mode: 'task',
        model: 'carbon',
        updated_at: 1700000000,
      }),
    );

    const unmatchedAgent = { id: 'sess-unmatched', session: { id: 'sess-unmatched', header: { delegationDepth: 0 } } };
    assert.equal(buildRelayRuntimeContext({ agent: unmatchedAgent }, { dataDir: dir }), '');

    const missingIdAgent = { id: '', session: { id: '   ', header: { delegationDepth: 0 } } };
    assert.equal(resolveExactSessionKeyFromAgent(missingIdAgent), null);
    assert.equal(buildRelayRuntimeContext({ agent: missingIdAgent }, { dataDir: dir }), '');

    const rootAgent = { id: 'sess-dsh-1', session: { id: 'sess-dsh-1', header: { delegationDepth: 0 } } };
    assert.equal(buildRelayRuntimeContext({ agent: rootAgent }, { dataDir: dir }), '');

    writeFileSync(
      join(relaysDir, 'sess-dsh-1.json'),
      JSON.stringify({
        session_key: 'sess-dsh-1',
        relay_enabled: true,
        mode: 'task',
        model: 'carbon',
        subagent_id: 'gemini-worker-relay',
        last_job_id: 'job-dsh-42',
        updated_at: 1700000000,
      }),
    );

    const activeText = buildRelayRuntimeContext(
      { agent: rootAgent },
      { dataDir: dir, executablePath: '/opt/GeminiWorker', gatewayBin: '/opt/gemini-worker-gateway' },
    );
    assert.match(activeText, /harness=dsh/);
    assert.match(activeText, /transport=local-http-gateway/);
    assert.match(activeText, /session_key=sess-dsh-1/);
    assert.match(activeText, /last_job_id=job-dsh-42/);
    assert.match(activeText, /send_message\(agent='gemini-worker-relay'/);
    assert.match(activeText, /http:\/\/127\.0\.0\.1:18489\/v1\/jobs/);
    assert.match(activeText, /\/opt\/gemini-worker-gateway" job submit --no-callback/);
    assert.match(activeText, /\/opt\/gemini-worker-gateway" job followup <last_job_id> --no-callback/);
    assert.match(activeText, /"no_callback": true/);
    assert.match(activeText, /\/opt\/gemini-worker-gateway" job status <job_id> --wait 30/);
    assert.match(activeText, /NEVER call clear_blocker/);
    assert.match(activeText, /POST \/v1\/jobs\/<job_id>\/recover/);
    assert.match(activeText, /\u27e8Gemini\u00b7task\u00b7carbon\u00b7job:<first 8 chars of job_id>\u27e9/);
    assert.doesNotMatch(activeText, /mcp__gemini_worker__/);

    // Subagent (delegationDepth > 0) MUST never receive recursive relay directives.
    const subAgents = [
      { id: 'child-1', session: { id: 'sess-dsh-1', header: { delegationDepth: 1 } } },
      { id: 'child-2', session: { id: 'sess-dsh-1', header: {} }, options: { subagentDepth: 1 } },
      { id: 'child-3', session: { id: 'sess-dsh-1', header: { origin: 'subagent' } } },
      { id: 'child-4', session: { id: 'sess-dsh-1', header: { parentSession: 'root-sess' } } },
    ];
    for (const sub of subAgents) {
      assert.equal(buildRelayRuntimeContext({ agent: sub }, { dataDir: dir }), '');
    }

    // Defensive fail-open: throwing getter on agent must return '' without crashing turn assembly.
    const throwingCtx = {
      get agent() {
        throw new Error('corrupt agent');
      },
    };
    assert.equal(buildRelayRuntimeContext(throwingCtx, { dataDir: dir }), '');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('parseRelayCommandArgs handles task, chat, thinking, status, off, and validation errors', () => {
  assert.deepEqual(parseRelayCommandArgs(''), { action: 'set', mode: 'task' });
  assert.deepEqual(parseRelayCommandArgs('chat high'), {
    action: 'set',
    mode: 'chat',
    model: undefined,
    thinking: 'high',
  });
  assert.deepEqual(parseRelayCommandArgs('chat carbon high'), {
    action: 'set',
    mode: 'chat',
    model: 'carbon',
    thinking: 'high',
  });
  assert.deepEqual(parseRelayCommandArgs('chat carbon thinking=medium'), {
    action: 'set',
    mode: 'chat',
    model: 'carbon',
    thinking: 'medium',
  });
  assert.deepEqual(parseRelayCommandArgs('status'), { action: 'status' });
  assert.deepEqual(parseRelayCommandArgs('off'), { action: 'off' });
  assert.equal(parseRelayCommandArgs('task carbon thinking=high').action, 'error');
  assert.equal(parseRelayCommandArgs('chat carbon thinking=ultra').action, 'error');
});

test('Cordis plugin apply wires systemPrompt.context (interpolate: false) and slash commands', async () => {
  assert.equal(pluginName, 'gemini-worker-relay');
  const registeredContexts = [];
  const registeredCommands = [];
  const mockCtx = {
    inject(services, fn) {
      if (services.includes('systemPrompt')) {
        fn({
          systemPrompt: {
            context(entry) {
              registeredContexts.push(entry);
            },
          },
        });
      }
      if (services.includes('commands')) {
        fn({
          commands: {
            register(def) {
              registeredCommands.push(def);
            },
          },
        });
      }
    },
  };

  apply(mockCtx, { executablePath: '/mock/GeminiWorker', dataDir: '/nonexistent' });
  assert.equal(registeredContexts.length, 1);
  assert.equal(registeredContexts[0].name, 'gemini-worker-relay');
  assert.equal(registeredContexts[0].interpolate, false);
  assert.equal(
    registeredContexts[0].text({ agent: { id: 'no-state', session: { id: 'no-state' } } }),
    '',
  );

  const cmdNames = registeredCommands.map((c) => c.name).sort();
  assert.deepEqual(cmdNames, ['gemini-worker-off', 'gemini-worker-relay']);
  for (const def of registeredCommands) {
    if (def.input !== undefined) {
      assert.equal(typeof def.input.hint, 'string');
      assert.ok(def.input.hint.trim().length > 0, `command "${def.name}" input.hint must not be empty`);
    }
  }
  const offDef = registeredCommands.find((c) => c.name === 'gemini-worker-off');
  assert.equal(offDef.input, undefined);

  // Missing session ID must fail closed instead of mutating default.json.
  const noSessionRes = await executeRelayCommand('status', { agent: {} }, {
    executablePath: '/mock/GeminiWorker',
  });
  assert.equal(noSessionRes.kind, 'error');
  assert.match(noSessionRes.text, /exact DSH session ID/i);

  const calls = [];
  const mockRunner = async (exe, args, _signal, extraEnv) => {
    calls.push({ exe, args, extraEnv });
    return JSON.stringify({
      session_key: 'sess-cmd',
      relay_enabled: args[1] === 'set',
      mode: 'chat',
      model: 'hydrogen',
      thinking: 'low',
    });
  };

  const invocation = { agent: { session: { id: 'Sess-Cmd' } }, rawInput: 'chat hydrogen low' };
  const onRes = await executeRelayCommand(invocation.rawInput, invocation, {
    executablePath: '/mock/GeminiWorker',
    dataDir: '/tmp/custom-gw-data',
    runWorker: mockRunner,
  });
  assert.equal(onRes.kind, 'success');
  assert.match(onRes.text, /Status: ON/);
  assert.deepEqual(calls[0], {
    exe: '/mock/GeminiWorker',
    args: ['relay-state', 'set', '--session', 'sess-cmd', '--enabled', 'true', '--mode', 'chat', '--model', 'hydrogen', '--thinking', 'low'],
    extraEnv: { GEMINI_WORKER_DATA_DIR: '/tmp/custom-gw-data' },
  });

  const offRes = await executeRelayOffCommand(invocation, {
    executablePath: '/mock/GeminiWorker',
    dataDir: '/tmp/custom-gw-data',
    runWorker: mockRunner,
  });
  assert.equal(offRes.kind, 'success');
  assert.match(offRes.text, /Status: OFF/);
  assert.deepEqual(calls[1], {
    exe: '/mock/GeminiWorker',
    args: ['relay-state', 'off', '--session', 'sess-cmd'],
    extraEnv: { GEMINI_WORKER_DATA_DIR: '/tmp/custom-gw-data' },
  });
});

test('validateLoopbackBaseUrl enforces strict 127.0.0.1 / ::1 loopback boundary', () => {
  assert.equal(validateLoopbackBaseUrl('http://127.0.0.1:18489'), 'http://127.0.0.1:18489');
  assert.equal(validateLoopbackBaseUrl('http://[::1]:18489/'), 'http://[::1]:18489');

  for (const bad of [
    'http://example.com:18489',
    'http://192.168.1.2:18489',
    'http://localhost:18489',
    'http://user:pass@127.0.0.1:18489',
    'ftp://127.0.0.1:18489',
    'not-a-url',
  ]) {
    assert.throws(() => validateLoopbackBaseUrl(bad), GatewayClientError);
  }
});

test('readGatewayApiKey fails closed on missing, insecure, or empty key files', () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-relay-key-'));
  try {
    // Missing key file
    assert.throws(
      () => readGatewayApiKey({ gatewayKeyFile: join(dir, 'missing.key') }),
      (err) => err instanceof GatewayClientError && err.code === 'missing_gateway_key',
    );

    // Insecure permissions (0644)
    const insecureKey = createTempKeyFile(dir, `${TEST_SECRET}\n`, 0o644);
    assert.throws(
      () => readGatewayApiKey({ gatewayKeyFile: insecureKey }),
      (err) => err instanceof GatewayClientError && err.code === 'insecure_key_permissions',
    );

    // Empty key file (0600)
    const emptyKey = join(dir, 'empty.key');
    writeFileSync(emptyKey, '   \n\n', { mode: 0o600 });
    chmodSync(emptyKey, 0o600);
    assert.throws(
      () => readGatewayApiKey({ gatewayKeyFile: emptyKey }),
      (err) => err instanceof GatewayClientError && err.code === 'empty_gateway_key',
    );

    // Valid 0600 key file
    const validKey = createTempKeyFile(dir, `${TEST_SECRET}\n# trailing comment\n`, 0o600);
    const loaded = readGatewayApiKey({ gatewayKeyFile: validKey });
    assert.equal(loaded.apiKey, TEST_SECRET);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('gateway client supports submit, bounded long-poll status, followup, cancel, answer, and provenance badge', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-relay-gw-'));
  const keyFile = createTempKeyFile(dir);
  const requests = [];
  const logs = [];
  let pollCount = 0;

  const mock = await startMockGateway((req, res, body) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    requests.push({
      method: req.method,
      path: url.pathname,
      search: url.search,
      auth: req.headers.authorization || '',
      body,
    });

    if (req.method === 'GET' && url.pathname === '/healthz') {
      return sendJson(res, 200, { ok: true });
    }
    if (req.headers.authorization !== `Bearer ${TEST_SECRET}`) {
      return sendJson(res, 401, {
        error: { code: 'invalid_api_key', type: 'authentication_error', message: 'Unauthorized' },
      });
    }
    if (req.method === 'POST' && url.pathname === '/v1/jobs') {
      return sendJson(res, 202, {
        job_id: 'job1234567890abcdef',
        mode: body.mode,
        model: body.model || 'carbon',
        state: 'queued',
      });
    }
    if (req.method === 'GET' && url.pathname === '/v1/jobs/job1234567890abcdef') {
      pollCount += 1;
      if (pollCount === 1) {
        return sendJson(res, 200, {
          job_id: 'job1234567890abcdef',
          mode: 'task',
          model: 'carbon',
          state: 'running',
        });
      }
      return sendJson(res, 200, {
        job_id: 'job1234567890abcdef',
        mode: 'task',
        model: 'carbon',
        actual_model: 'carbon',
        state: 'done',
        answer: 'Audit complete: 0 regressions.',
      });
    }
    if (req.method === 'POST' && url.pathname === '/v1/jobs/job1234567890abcdef/followup') {
      return sendJson(res, 200, {
        job_id: 'job9988776655443322',
        parent_job_id: 'job1234567890abcdef',
        mode: 'task',
        model: 'carbon',
        state: 'done',
        answer: 'Followup verified.',
      });
    }
    if (req.method === 'POST' && url.pathname === '/v1/jobs/job1234567890abcdef/cancel') {
      return sendJson(res, 200, { job_id: 'job1234567890abcdef', state: 'canceled' });
    }
    if (req.method === 'POST' && url.pathname === '/v1/jobs/job1234567890abcdef/answer') {
      return sendJson(res, 200, { ok: true, job_id: 'job1234567890abcdef' });
    }
    return sendJson(res, 404, { error: { code: 'endpoint_not_found', message: 'Not found' } });
  });

  try {
    const client = createGatewayClient({
      gatewayUrl: mock.baseUrl,
      gatewayKeyFile: keyFile,
      logger: (line) => logs.push(line),
    });

    const health = await client.healthz();
    assert.deepEqual(health, { ok: true });

    // Full submit -> long-poll -> done turn
    const turn1 = await client.runRelayTurn({
      mode: 'task',
      prompt: 'Audit this module',
      project: '/tmp/sample-repo',
      model: 'carbon',
      waitSeconds: 20,
      pollIntervalMs: 10,
      maxDurationMs: 5000,
    });
    assert.equal(turn1.state, 'done');
    assert.equal(turn1.job_id, 'job1234567890abcdef');
    assert.equal(turn1.badge, '\u27e8Gemini\u00b7task\u00b7carbon\u00b7job:job12345\u27e9');
    assert.equal(turn1.formatted_answer, '\u27e8Gemini\u00b7task\u00b7carbon\u00b7job:job12345\u27e9\nAudit complete: 0 regressions.');
    assert.equal(pollCount, 2);

    const submitReq = requests.find((r) => r.method === 'POST' && r.path === '/v1/jobs');
    assert.equal(submitReq?.body?.no_callback, true);
    assert.equal(submitReq?.body?.callback, undefined);

    const statusReqs = requests.filter((r) => r.method === 'GET' && r.path === '/v1/jobs/job1234567890abcdef');
    assert.equal(statusReqs.length, 2);
    assert.match(statusReqs[0].search, /^\?wait_seconds=\d+$/);

    // Followup turn
    const turn2 = await client.runRelayTurn({
      mode: 'task',
      prompt: 'Check edge cases too',
      model: 'carbon',
      lastJobId: 'job1234567890abcdef',
    });
    assert.equal(turn2.state, 'done');
    assert.equal(turn2.job_id, 'job9988776655443322');
    assert.equal(turn2.badge, '\u27e8Gemini\u00b7task\u00b7carbon\u00b7job:job99887\u27e9');
    assert.match(turn2.formatted_answer, /^\u27e8Gemini\u00b7task\u00b7carbon\u00b7job:job99887\u27e9\nFollowup verified\.$/);

    const followupReq = requests.find(
      (r) => r.method === 'POST' && r.path === '/v1/jobs/job1234567890abcdef/followup',
    );
    assert.equal(followupReq?.body?.no_callback, true);
    assert.equal(followupReq?.body?.callback, undefined);

    // Cancel & Answer
    const canceled = await client.cancelJob('job1234567890abcdef', { force: true });
    assert.equal(canceled.state, 'canceled');
    const answered = await client.answerQuestion('job1234567890abcdef', { choice: 1, expectedQuestionSha256: 'abc123' });
    assert.equal(answered.ok, true);

    // Zero secret leakage in logs
    for (const line of logs) {
      assert.ok(!line.includes(TEST_SECRET), 'secret leaked to logger');
      assert.ok(!line.includes('Bearer '), 'Authorization header leaked to logger');
    }
  } finally {
    await mock.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('unconfirmed jobs NEVER auto-resend and support read-only recover; blocked jobs stop without clear_blocker', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-relay-safety-'));
  const keyFile = createTempKeyFile(dir);
  let submitCalls = 0;
  let recoverCalls = 0;
  let clearBlockerCalls = 0;

  const mock = await startMockGateway((req, res, body) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname.includes('clear_blocker')) {
      clearBlockerCalls += 1;
      return sendJson(res, 403, { error: { code: 'forbidden', message: 'Forbidden' } });
    }
    if (req.method === 'POST' && url.pathname === '/v1/jobs') {
      submitCalls += 1;
      if (body.prompt.includes('unconfirmed')) {
        return sendJson(res, 202, { job_id: 'job_unconf_01', mode: 'chat', model: 'carbon', state: 'running' });
      }
      return sendJson(res, 202, { job_id: 'job_blocked_01', mode: 'chat', model: 'carbon', state: 'running' });
    }
    if (req.method === 'GET' && url.pathname === '/v1/jobs/job_unconf_01') {
      return sendJson(res, 200, { job_id: 'job_unconf_01', mode: 'chat', model: 'carbon', state: 'unconfirmed' });
    }
    if (req.method === 'POST' && url.pathname === '/v1/jobs/job_unconf_01/recover') {
      recoverCalls += 1;
      return sendJson(res, 200, {
        ok: true,
        job_id: 'job_unconf_01',
        state: 'done',
        answer: 'Recovered verbatim answer.',
      });
    }
    if (req.method === 'GET' && url.pathname === '/v1/jobs/job_blocked_01') {
      return sendJson(res, 200, {
        job_id: 'job_blocked_01',
        mode: 'chat',
        model: 'carbon',
        state: 'running',
        blocked_reason: 'composer_has_draft',
      });
    }
    return sendJson(res, 404, { error: { code: 'not_found', message: 'Not found' } });
  });

  try {
    const client = createGatewayClient({ gatewayUrl: mock.baseUrl, gatewayKeyFile: keyFile });

    // Unconfirmed: must NOT resubmit; must flag requires_recover
    const unconf = await client.runRelayTurn({
      mode: 'chat',
      prompt: 'trigger unconfirmed',
      pollIntervalMs: 10,
      maxDurationMs: 2000,
    });
    assert.equal(submitCalls, 1);
    assert.equal(unconf.state, 'unconfirmed');
    assert.equal(unconf.requires_recover, true);
    assert.equal(unconf.auto_resent, false);

    // Explicit read-only recover
    const recovered = await client.recoverJob('job_unconf_01', { allowSwitch: false, waitSeconds: 5 });
    assert.equal(recoverCalls, 1);
    assert.equal(recovered.state, 'done');
    assert.equal(recovered.answer, 'Recovered verbatim answer.');

    // Blocked: stops immediately and never invokes clear_blocker
    const blocked = await client.runRelayTurn({
      mode: 'chat',
      prompt: 'trigger blocked',
      pollIntervalMs: 10,
      maxDurationMs: 2000,
    });
    assert.equal(blocked.blocked, true);
    assert.equal(blocked.blocked_reason, 'composer_has_draft');
    assert.equal(clearBlockerCalls, 0);
    assert.equal(typeof client.clearBlocker, 'undefined');
  } finally {
    await mock.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('gateway client handles errors, timeouts, redirects, and redacts secrets from all error messages', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-relay-err-'));
  const keyFile = createTempKeyFile(dir);

  const mock = await startMockGateway((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (req.method === 'POST' && url.pathname === '/v1/jobs') {
      // Simulate an upstream error that accidentally echoes a Bearer token and key
      return sendJson(res, 500, {
        error: {
          code: 'upstream_error',
          message: `Upstream failure with Authorization: Bearer ${TEST_SECRET} and ${TEST_SECRET}`,
        },
      });
    }
    if (req.method === 'GET' && url.pathname === '/v1/jobs/job_slow_1') {
      return sendJson(res, 200, { job_id: 'job_slow_1', state: 'running' });
    }
    if (req.method === 'GET' && url.pathname === '/v1/jobs/job_redirect_1') {
      res.writeHead(302, { Location: 'http://example.com/steal' });
      res.end();
      return;
    }
    return sendJson(res, 404, { error: { code: 'not_found', message: 'Not found' } });
  });

  try {
    const client = createGatewayClient({ gatewayUrl: mock.baseUrl, gatewayKeyFile: keyFile });

    // Error response must be sanitized (zero secret leakage)
    await assert.rejects(
      () => client.submitJob({ mode: 'chat', prompt: 'hello' }),
      (err) => {
        assert.ok(err instanceof GatewayClientError);
        assert.equal(err.status, 500);
        assert.equal(err.code, 'upstream_error');
        assert.ok(!err.message.includes(TEST_SECRET), 'secret leaked into error message');
        assert.match(err.message, /Bearer \[REDACTED\]/);
        return true;
      },
    );

    // Timeout during long-poll waitForJob
    await assert.rejects(
      () => client.waitForJob('job_slow_1', { waitSeconds: 0, maxDurationMs: 120, pollIntervalMs: 30 }),
      (err) => err instanceof GatewayClientError && err.code === 'timeout' && err.jobId === 'job_slow_1',
    );

    // HTTP redirect must be rejected (prevents Authorization leakage)
    await assert.rejects(
      () => client.getJobStatus('job_redirect_1'),
      (err) => err instanceof GatewayClientError && err.code === 'gateway_unreachable',
    );

    // Direct redaction helper check
    assert.equal(
      redactSecrets(`Header Bearer ${TEST_SECRET} key=${TEST_SECRET}`, TEST_SECRET),
      'Header Bearer [REDACTED] key=[REDACTED]',
    );
    assert.equal(
      formatProvenanceBadge({ mode: 'chat', model: 'hydrogen', jobId: 'abcdefgh1234' }),
      '\u27e8Gemini\u00b7chat\u00b7hydrogen\u00b7job:abcdefgh\u27e9',
    );
  } finally {
    await mock.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('submitJob and followupJob default to no_callback: true and omit it when explicit callback is provided', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-relay-nocb-'));
  const keyFile = createTempKeyFile(dir);
  const recorded = [];

  const mock = await startMockGateway((req, res, body) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    recorded.push({ method: req.method, path: url.pathname, body });
    if (req.method === 'POST' && url.pathname === '/v1/jobs') {
      return sendJson(res, 202, { job_id: 'job_parent_cb', mode: body.mode || 'task', state: 'done', answer: 'ok' });
    }
    if (req.method === 'POST' && url.pathname === '/v1/jobs/job_parent_cb/followup') {
      return sendJson(res, 202, { job_id: 'job_child_cb', parent_job_id: 'job_parent_cb', mode: 'task', state: 'done', answer: 'ok' });
    }
    return sendJson(res, 404, { error: { code: 'not_found', message: 'Not found' } });
  });

  try {
    const client = createGatewayClient({ gatewayUrl: mock.baseUrl, gatewayKeyFile: keyFile });
    const explicitCallback = { to: 'bot:ops', type: 'handoff', chat: 'new' };

    // 1. Default submitJob & followupJob send no_callback: true (no callback field)
    await client.submitJob({ mode: 'chat', prompt: 'default submit' });
    await client.followupJob('job_parent_cb', { prompt: 'default followup' });
    assert.equal(recorded[0].body.no_callback, true);
    assert.equal('callback' in recorded[0].body, false);
    assert.equal(recorded[1].body.no_callback, true);
    assert.equal('callback' in recorded[1].body, false);

    // 2. Explicit callback on submitJob & followupJob omits no_callback
    await client.submitJob({ mode: 'chat', prompt: 'cb submit', callback: explicitCallback });
    await client.followupJob('job_parent_cb', { prompt: 'cb followup', callback: explicitCallback });
    assert.deepEqual(recorded[2].body.callback, explicitCallback);
    assert.equal('no_callback' in recorded[2].body, false);
    assert.deepEqual(recorded[3].body.callback, explicitCallback);
    assert.equal('no_callback' in recorded[3].body, false);

    // 3. Explicit noCallback: false omits no_callback when no callback is provided
    await client.submitJob({ mode: 'chat', prompt: 'opt-out false', noCallback: false });
    assert.equal('no_callback' in recorded[4].body, false);
    assert.equal('callback' in recorded[4].body, false);

    // 4. Conflicting callback + noCallback: true fails fast client-side
    await assert.rejects(
      () => client.submitJob({ mode: 'chat', prompt: 'conflict', callback: explicitCallback, noCallback: true }),
      (err) => err instanceof GatewayClientError && err.code === 'invalid_parameter',
    );
    await assert.rejects(
      () => client.followupJob('job_parent_cb', { prompt: 'conflict', callback: explicitCallback, noCallback: true }),
      (err) => err instanceof GatewayClientError && err.code === 'invalid_parameter',
    );
    assert.equal(recorded.length, 5);

    // 5. runRelayTurn forwards explicit callback without setting no_callback: true
    await client.runRelayTurn({ mode: 'chat', prompt: 'turn cb', callback: explicitCallback });
    assert.deepEqual(recorded[5].body.callback, explicitCallback);
    assert.equal('no_callback' in recorded[5].body, false);
  } finally {
    await mock.close();
    rmSync(dir, { recursive: true, force: true });
  }
});
