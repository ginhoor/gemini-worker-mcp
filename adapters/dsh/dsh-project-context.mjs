/** Keep project identity tied to the calling DSH Session, while allowing disjoint subpaths for parallel tracks. */
import { resolve } from 'node:path';

const SUBMIT_TOOL_NAMES = new Set([
  'mcp__gemini_worker__submit',
  'mcp__gemini_desktop__submit',
]);

export function withSessionProject(definition, workingDirectory) {
  if (!SUBMIT_TOOL_NAMES.has(definition.name)) return definition;
  const origProperties = definition.parameters?.properties ?? {};
  const origProject = origProperties.project ?? {};
  const properties = {
    ...origProperties,
    project: {
      ...origProject,
      description:
        'Optional working directory for mode=task. Omit to default to the current DSH Session directory. ' +
        'For parallel sub-tracks in the same repo, pass disjoint existing subdirectories (relative to Session dir, e.g. "src/vm", or absolute/~/ path).',
    },
  };
  return {
    ...definition,
    description:
      definition.description +
      ' In DSH, omitting project uses the current Session directory automatically. ' +
      'To run parallel tasks within one repo, pass disjoint existing subdirectory paths in project (relative to Session dir or absolute). ' +
      'Followups retain their original project.',
    parameters: { ...definition.parameters, properties },
    async execute(args, exec) {
      if (args?.mode !== 'task') return definition.execute(args, exec);
      if (args.folder === '') {
        const { project: _ignored, ...withoutProject } = args;
        return definition.execute(withoutProject, exec);
      }
      const raw = typeof args.project === 'string' ? args.project.trim() : '';
      if (raw && (raw.startsWith('/') || raw === '~' || raw.startsWith('~/'))) {
        exec.signal?.throwIfAborted();
        return definition.execute({ ...args, project: raw }, exec);
      }
      if (!exec.agent) throw new Error('Gemini Task requires a DSH Session directory.');
      const sessionDir = await workingDirectory.ensure(exec.agent, exec.signal);
      exec.signal?.throwIfAborted();
      const project = raw ? resolve(sessionDir, raw) : sessionDir;
      return definition.execute({ ...args, project }, exec);
    },
  };
}
