import assert from 'node:assert/strict';
import test from 'node:test';
import { withSessionProject } from './dsh-project-context.mjs';

const definition = {
  name: 'mcp__gemini_worker__submit',
  description: 'Delegate.',
  parameters: { type: 'object', properties: { prompt: {}, mode: {}, project: {}, folder: {} } },
  projectContent: () => 'original projection',
  execute: async (args, exec) => ({ args, exec }),
};

test('omitted project uses each Session directory, including after cd', async () => {
  const directories = new Map();
  const a = {}, b = {};
  directories.set(a, '/Users/service/Workspace/a');
  directories.set(b, '/Users/service/Workspace/b');
  const wrapped = withSessionProject(definition, {
    async ensure(agent) { return directories.get(agent); },
  });
  const args = Object.freeze({ mode: 'task', prompt: 'read', folder: 'old-alias' });
  const signal = new AbortController().signal;
  const results = await Promise.all([a, b].map(agent => wrapped.execute(args, { agent, signal })));
  assert.equal(results[0].args.project, directories.get(a));
  assert.equal(results[1].args.project, directories.get(b));
  directories.set(a, '/Users/service/Workspace/c');
  assert.equal((await wrapped.execute(args, { agent: a, signal })).args.project, directories.get(a));
  assert.equal(wrapped.projectContent, definition.projectContent);
  assert.ok(wrapped.parameters.properties.project);
});

test('explicit relative or absolute subpaths enable parallel sub-tracks', async () => {
  const session = {};
  const wrapped = withSessionProject(definition, {
    async ensure() { return '/Users/demo/Workspace/sample-project'; },
  });
  const signal = new AbortController().signal;
  const rel1 = await wrapped.execute({ mode: 'task', prompt: 'vm', project: 'src/vm' }, { agent: session, signal });
  const rel2 = await wrapped.execute({ mode: 'task', prompt: 'gfx', project: './src/gfx' }, { agent: session, signal });
  const abs = await wrapped.execute(
    { mode: 'task', prompt: 'plat', project: '/Users/demo/Workspace/sample-project/src/platform' },
    { agent: session, signal },
  );
  const tilde = await wrapped.execute(
    { mode: 'task', prompt: 'home', project: '~/Workspace/sample-project/src/audio' },
    { agent: session, signal },
  );
  assert.equal(rel1.args.project, '/Users/demo/Workspace/sample-project/src/vm');
  assert.equal(rel2.args.project, '/Users/demo/Workspace/sample-project/src/gfx');
  assert.equal(abs.args.project, '/Users/demo/Workspace/sample-project/src/platform');
  assert.equal(tilde.args.project, '~/Workspace/sample-project/src/audio');
});

test('chat, opt out and followup retain their original behavior', async () => {
  const wrapped = withSessionProject(definition, { ensure() { throw new Error('unexpected ensure'); } });
  const exec = { signal: new AbortController().signal };
  const chat = { prompt: 'chat' };
  assert.equal((await wrapped.execute(chat, exec)).args, chat);
  assert.deepEqual((await wrapped.execute({ mode: 'task', folder: '', project: '/ignored' }, exec)).args,
    { mode: 'task', folder: '' });
  const followup = { ...definition, name: 'mcp__gemini_worker__followup' };
  assert.equal(withSessionProject(followup, {}), followup);
  // Legacy server name gemini_desktop remains supported during migration.
  const legacySubmit = withSessionProject(
    { ...definition, name: 'mcp__gemini_desktop__submit' },
    { async ensure() { return '/Users/demo/Workspace/legacy'; } },
  );
  const legacyRes = await legacySubmit.execute(
    { mode: 'task', prompt: 'compat' },
    { agent: {}, signal: new AbortController().signal },
  );
  assert.equal(legacyRes.args.project, '/Users/demo/Workspace/legacy');
});

test('missing Session, unavailable directory and cancellation never dispatch', async () => {
  const wrapped = withSessionProject(definition, { async ensure() { throw new Error('directory missing'); } });
  const args = { mode: 'task', prompt: 'read' };
  const exec = { agent: {}, signal: new AbortController().signal };
  await assert.rejects(wrapped.execute(args, { ...exec, agent: undefined }), /Session/);
  await assert.rejects(wrapped.execute({ ...args, project: 'src/vm' }, { ...exec, agent: undefined }), /Session/);
  await assert.rejects(wrapped.execute(args, exec), /directory missing/);
  const control = new AbortController();
  const canceled = withSessionProject(definition, { async ensure() { control.abort(); return '/project'; } });
  await assert.rejects(canceled.execute(args, { ...exec, signal: control.signal }), { name: 'AbortError' });
  const preAborted = new AbortController();
  preAborted.abort();
  await assert.rejects(
    wrapped.execute({ mode: 'task', prompt: 'abs', project: '/Users/service/Workspace/a' }, { signal: preAborted.signal }),
    { name: 'AbortError' },
  );
});
