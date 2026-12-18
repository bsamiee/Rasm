import { join } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { evaluate } from '@rasm/nx/evaluate';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('worker evaluate pool', () => {
    const Reply = Schema.Struct({ label: Schema.String, value: Schema.Int });

    it('reuses workers across evaluations without bleeding dynamic JSON imports between configs', async ({ workspace }) => {
        workspace.write({
            'worker.mjs': ["import { pathToFileURL } from 'node:url';", 'export async function handle({ entry }) {', '    const mod = await import(pathToFileURL(entry).href);', '    return mod.default();', '}'].join('\n'),
            'a/data.json': '{ "value": 1 }',
            'a/config.mjs': [
                "import { pathToFileURL } from 'node:url';",
                "import { join } from 'node:path';",
                'export default async () => {',
                "    const { default: data } = await import(pathToFileURL(join(import.meta.dirname, 'data.json')).href, { with: { type: 'json' } });",
                "    return { label: 'a', value: data.value };",
                '};',
            ].join('\n'),
            'b/data.json': '{ "value": 2 }',
            'b/config.mjs': [
                "import { pathToFileURL } from 'node:url';",
                "import { join } from 'node:path';",
                'export default async () => {',
                "    const { default: data } = await import(pathToFileURL(join(import.meta.dirname, 'data.json')).href, { with: { type: 'json' } });",
                "    return { label: 'b', value: data.value };",
                '};',
            ].join('\n'),
        });
        const worker = pathToFileURL(join(workspace.root, 'worker.mjs')).href;

        const first = await Effect.runPromise(evaluate({ worker, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/config.mjs' } }));
        const second = await Effect.runPromise(evaluate({ worker, reply: Reply, source: { workspaceRoot: workspace.root, file: 'b/config.mjs' } }));

        expect(first).toStrictEqual({ label: 'a', value: 1, loaded: ['a/config.mjs', 'a/data.json'] });
        expect(second).toStrictEqual({ label: 'b', value: 2, loaded: ['b/config.mjs', 'b/data.json'] });
    });

    it('reevaluates the same pooled ESM entry on an environment change and isolates its mutations', async ({ workspace, onTestFinished }) => {
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        workspace.write({
            'env-worker.mjs': [
                "import { pathToFileURL } from 'node:url';",
                'export async function handle({ entry, mutate }) {',
                '    const { default: seen } = await import(pathToFileURL(entry).href);',
                "    const leaked = process.env.WORKER_LEAK_TEST ?? 'clean';",
                "    if (mutate) { process.env.WORKER_LEAK_TEST = 'leaked'; }",
                '    return { label: `${seen}:${leaked}`, value: 1 };',
                '}',
            ].join('\n'),
            'a/#100% ready.mjs': "export default process.env.WORKER_SYNC_TEST ?? 'unset';",
        });
        const worker = pathToFileURL(join(workspace.root, 'env-worker.mjs')).href;

        vi.stubEnv('WORKER_SYNC_TEST', 'first');
        const source = { workspaceRoot: workspace.root, file: 'a/#100% ready.mjs' };
        const first = await Effect.runPromise(evaluate({ worker, reply: Reply, source, task: { mutate: true } }));
        vi.stubEnv('WORKER_SYNC_TEST', 'second');
        const second = await Effect.runPromise(evaluate({ worker, reply: Reply, source, task: { mutate: false } }));

        expect([first.label, second.label, process.env['WORKER_LEAK_TEST']]).toStrictEqual(['first:clean', 'second:clean', undefined]);
    });

    it('isolates module-level worker state across evaluations when fresh is true', async ({ workspace }) => {
        workspace.write({ 'stateful-worker.mjs': ['let count = 0;', 'export function handle() {', '    count += 1;', '    return { label: `call:${count}`, value: count };', '}'].join('\n'), 'a/config.mjs': 'export default {};\n' });
        const worker = pathToFileURL(join(workspace.root, 'stateful-worker.mjs')).href;

        const firstFresh = await Effect.runPromise(evaluate({ worker, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/config.mjs' }, fresh: true }));
        const secondFresh = await Effect.runPromise(evaluate({ worker, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/config.mjs' }, fresh: true }));

        expect([firstFresh.value, secondFresh.value]).toStrictEqual([1, 1]);
    });
});
