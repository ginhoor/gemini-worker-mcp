import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

import { apply, name as pluginName } from './index.mjs';
import {
  buildRelayRuntimeContext,
  executeRelayCommand,
  executeRelayOffCommand,
  normalizeSessionKey,
  parseRelayCommandArgs,
} from './relay-core.mjs';

test('normalizeSessionKey matches Swift RelayStore semantics', () => {
  assert.equal(normalizeSessionKey('Conv_123-ABC'), 'conv_123-abc');
  assert.equal(normalizeSessionKey('  '), 'default');
  const hashed = normalizeSessionKey('weird/path/with spaces');
  assert.match(hashed, /^s_[0-9a-f]{32}$/);
  // Must stay deterministic across runs.
  assert.equal(hashed, normalizeSessionKey('weird/path/with spaces'));
});

test('buildRelayRuntimeContext is O(1) silent when inactive or inside a subagent', () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-relay-test-'));
  try {
    const relaysDir = join(dir, 'relays');
    mkdirSync(relaysDir, { recursive: true });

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
      { dataDir: dir, executablePath: '/opt/GeminiWorker' },
    );
    assert.match(activeText, /harness=dsh/);
    assert.match(activeText, /session_key=sess-dsh-1/);
    assert.match(activeText, /last_job_id=job-dsh-42/);
    assert.match(activeText, /send_message\(agent='gemini-worker-relay'/);
    assert.match(activeText, /\/opt\/GeminiWorker" watch <job_id>/);
    assert.match(activeText, /NEVER call clear_blocker/);
    assert.match(activeText, /recover_answer/);

    // Subagent (delegationDepth > 0) MUST never receive recursive relay directives.
    const subAgent = {
      id: 'child-1',
      session: { id: 'sess-dsh-1', header: { delegationDepth: 1 } },
    };
    assert.equal(buildRelayRuntimeContext({ agent: subAgent }, { dataDir: dir }), '');

    const runtimeSubAgent = {
      id: 'child-2',
      session: { id: 'sess-dsh-1', header: {} },
      options: { subagentDepth: 1 },
    };
    assert.equal(buildRelayRuntimeContext({ agent: runtimeSubAgent }, { dataDir: dir }), '');

    const originSubAgent = {
      id: 'child-3',
      session: { id: 'sess-dsh-1', header: { origin: 'subagent' } },
    };
    assert.equal(buildRelayRuntimeContext({ agent: originSubAgent }, { dataDir: dir }), '');

    const parentSessionSubAgent = {
      id: 'child-4',
      session: { id: 'sess-dsh-1', header: { parentSession: 'root-sess' } },
    };
    assert.equal(buildRelayRuntimeContext({ agent: parentSessionSubAgent }, { dataDir: dir }), '');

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
  // Enforce real @deepseek-ai/dsh-commands normalizeDefinition contract:
  // when `input` is present, `input.hint.trim()` MUST be non-empty.
  for (const def of registeredCommands) {
    if (def.input !== undefined) {
      assert.equal(typeof def.input.hint, 'string');
      assert.ok(def.input.hint.trim().length > 0, `command "${def.name}" input.hint must not be empty`);
    }
  }
  const offDef = registeredCommands.find((c) => c.name === 'gemini-worker-off');
  assert.equal(offDef.input, undefined);

  // Verify command executors construct safe argv calls without shell interpolation
  // and forward custom `dataDir` via `GEMINI_WORKER_DATA_DIR`.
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
