/**
 * Native DSH Cordis plugin for Gemini Worker quota-saving subagent relay (local HTTP gateway).
 *
 * - Registers `/gemini-worker-relay` and `/gemini-worker-off` slash commands when `commands` is present.
 * - Injects O(1) per-session runtime context via `systemPrompt.context(...)` when `systemPrompt` is present,
 *   matching the exact DSH session ID with zero `default` fallback, skipping subagents (`delegationDepth > 0`)
 *   and inactive sessions with zero subprocess overhead.
 */
import {
  buildRelayRuntimeContext,
  executeRelayCommand,
  executeRelayOffCommand,
} from './relay-core.mjs';

export const name = 'gemini-worker-relay';

export function apply(ctx, config = {}) {
  const options = {
    executablePath: config?.executablePath,
    dataDir: config?.dataDir,
    gatewayUrl: config?.gatewayUrl,
    gatewayKeyFile: config?.gatewayKeyFile,
    gatewayBin: config?.gatewayBin,
  };

  ctx.inject(['systemPrompt'], (spCtx) => {
    spCtx.systemPrompt.context({
      name: 'gemini-worker-relay',
      order: 250,
      interpolate: false,
      text: (assemblyCtx) => buildRelayRuntimeContext(assemblyCtx, options),
    });
  });

  ctx.inject(['commands'], (cmdCtx) => {
    cmdCtx.commands.register({
      definitionId: 'gemini-worker-relay/relay',
      name: 'gemini-worker-relay',
      description:
        '开启或切换 Gemini Worker 省额中继模式（通过本机 HTTP 网关隔离 DSH 子代理转发）。Enable or configure Gemini Worker HTTP-gateway subagent relay for this DSH session.',
      input: {
        hint: '[task|chat] [model] [thinking=low|medium|high] | status | off',
        attachments: false,
      },
      handler: (invocation) => executeRelayCommand(invocation.rawInput, invocation, options),
    });

    cmdCtx.commands.register({
      definitionId: 'gemini-worker-relay/off',
      name: 'gemini-worker-off',
      description:
        '关闭当前 DSH 会话的 Gemini Worker 省额中继转发。Disable Gemini Worker subagent relay for this DSH session.',
      handler: (invocation) => executeRelayOffCommand(invocation, options),
    });
  });
}
