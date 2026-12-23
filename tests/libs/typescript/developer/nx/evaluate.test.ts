import { utimesSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { evaluate } from '@rasm/nx/evaluate';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Formatter, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Reply = Schema.Struct({ label: Schema.String, value: Schema.Int });

// --- [FIXTURES] ------------------------------------------------------------------------

const dataConfig = (label: string) => `import data from './data.json' with { type: 'json' };\n\nexport default () => ({ label: '${label}', value: data.value });\n`;
const test = Workspace.it.extend('evaluated', ({ workspace }) => {
    const worker = pathToFileURL(join(workspace.write({ 'worker.mjs': "import { pathToFileURL } from 'node:url';\n\nexport const handle = async ({ entry }) => (await import(pathToFileURL(entry).href)).default();\n" }).root, 'worker.mjs')).href;
    return (file: string) => Effect.runPromise(evaluate({ worker, reply: Reply, source: { workspaceRoot: workspace.root, file } }));
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('evaluate', () => {
    test('answers each config from its own modules through one pool and names the workspace files each loaded', async ({ workspace, evaluated }) => {
        workspace.write({ 'a/data.json': '{ "value": 1 }', 'a/config.mjs': dataConfig('a'), 'b/data.json': '{ "value": 2 }', 'b/config.mjs': dataConfig('b') });

        const answers = [await evaluated('a/config.mjs'), await evaluated('b/config.mjs')];

        expect(answers).toStrictEqual([
            { label: 'a', value: 1, loaded: ['a/config.mjs', 'a/data.json'] },
            { label: 'b', value: 2, loaded: ['b/config.mjs', 'b/data.json'] },
        ]);
    });

    test('answers an edited config and its changed dependency from their new contents', async ({ workspace, evaluated }) => {
        workspace.write({ 'a/data.json': '{ "value": 19 }', 'a/config.mjs': dataConfig('first') });
        const first = await evaluated('a/config.mjs');
        workspace.write({ 'a/data.json': '{ "value": 73 }', 'a/config.mjs': dataConfig('later') });
        ['a/config.mjs', 'a/data.json'].forEach((file) => utimesSync(join(workspace.root, file), 2_000_000_000, 2_000_000_000));

        await expect(evaluated('a/config.mjs')).resolves.toStrictEqual({ label: 'later', value: 73, loaded: ['a/config.mjs', 'a/data.json'] });
        expect(first).toStrictEqual({ label: 'first', value: 19, loaded: ['a/config.mjs', 'a/data.json'] });
    });

    test('names neither installed packages nor modules outside the workspace among the files a config loaded', async ({ workspace, evaluated, scratch }) => {
        const outside = join(scratch('evaluate-outside-'), 'shared.mjs');
        workspace.write({ 'node_modules/dep/package.json': '{ "name": "dep", "type": "module", "exports": "./index.mjs" }', 'node_modules/dep/index.mjs': 'export const value = 2;\n', 'a/local.mjs': 'export const label = "local";\n' });
        workspace.write({ 'a/config.mjs': `import { value } from 'dep';\nimport { label } from './local.mjs';\nimport { offset } from ${Formatter.formatJson(pathToFileURL(outside).href)};\n\nexport default () => ({ label, value: value + offset });\n` });
        writeFileSync(outside, 'export const offset = 1;\n');

        await expect(evaluated('a/config.mjs')).resolves.toStrictEqual({ label: 'local', value: 3, loaded: ['a/config.mjs', 'a/local.mjs'] });
    });

    test('evaluates a config again under changed variables, and a variable one config sets reaches no other', async ({ workspace }) => {
        workspace.write({
            'variables.mjs':
                "import { pathToFileURL } from 'node:url';\n\nexport const handle = async ({ entry, mutate }) => {\n    const { default: seen } = await import(pathToFileURL(entry).href);\n    const leaked = process.env.WORKER_LEAK ?? 'clean';\n    process.env.WORKER_LEAK = mutate ? 'leaked' : leaked;\n    return { label: `${seen}:${leaked}`, value: 1 };\n};\n",
            'a/#100% ready.mjs': "export default process.env.WORKER_STAGE ?? 'unset';\n",
        });
        const run = (task: Record<string, unknown>) => Effect.runPromise(evaluate({ worker: pathToFileURL(join(workspace.root, 'variables.mjs')).href, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/#100% ready.mjs' }, task }));

        vi.stubEnv('WORKER_STAGE', 'first');
        const first = await run({ mutate: true });
        vi.stubEnv('WORKER_STAGE', 'second');
        const second = await run({ mutate: false });

        expect([first.label, second.label, process.env['WORKER_LEAK']]).toStrictEqual(['first:clean', 'second:clean', undefined]);
    });

    test('starts from fresh module state on each fresh evaluation', async ({ workspace }) => {
        workspace.write({ 'counting.mjs': 'let count = 0;\n\nexport const handle = () => {\n    count += 1;\n    return { label: "count", value: count };\n};\n', 'a/config.mjs': 'export default {};\n' });
        const run = () => Effect.runPromise(evaluate({ worker: pathToFileURL(join(workspace.root, 'counting.mjs')).href, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/config.mjs' }, fresh: true }));

        await expect(Promise.all([run(), run()]).then((answers) => answers.map(({ value }) => value))).resolves.toStrictEqual([1, 1]);
    });

    test.for([
        { case: 'exports no handle', worker: 'export const other = 1;\n', reason: /exports no handle function$/v },
        { case: 'throws', worker: "export const handle = () => {\n    throw new Error('config refused');\n};\n", reason: /^config refused$/v },
        { case: 'rejects', worker: "export const handle = () => Promise.reject(new Error('config refused'));\n", reason: /^config refused$/v },
    ])('fails naming the config where its worker $case', async ({ worker, reason }, { workspace }) => {
        workspace.write({ 'refusing.mjs': worker, 'a/config.mjs': 'export default {};\n' });

        const failure = await Effect.runPromise(evaluate({ worker: pathToFileURL(join(workspace.root, 'refusing.mjs')).href, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/config.mjs' } }))
            .then(() => undefined)
            .catch((error: unknown) => error);

        expect([matchError(reason)(failure), matchError(/^a\/config\.mjs$/v)(failure)]).toStrictEqual([true, true]);
    });
});
