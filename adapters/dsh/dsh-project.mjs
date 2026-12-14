/** Use the installed official MCP client with the calling Session's directory. */
import { createRequire } from 'node:module';
import { realpathSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { withSessionProject } from './dsh-project-context.mjs';

const require = createRequire(realpathSync(process.argv[1]));
const client = await import(pathToFileURL(require.resolve('@deepseek-ai/dsh-mcp-client')).href);
export const name = 'gemini-desktop-project';
export const Config = client.Config;
export const inject = ['tools', 'workingDirectory'];

export async function apply(ctx, config) {
  const registry = ctx.tools;
  const tools = Object.create(registry, {
    register: {
      value: (definition) => registry.register(withSessionProject(definition, ctx.workingDirectory)),
    },
  });
  await client.apply(ctx.extend({ tools }), config);
}
