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

const test = Workspace.it.extend('evaluateConfig', ({ workspace }) => {
    const module = pathToFileURL(join(workspace.write({ 'worker.mjs': "import { pathToFileURL } from 'node:url';\n\nexport const handle = async ({ entry }) => (await import(pathToFileURL(entry).href)).default();\n" }).root, 'worker.mjs')).href;
    return (file: string) => Effect.runPromise(evaluate({ module, reply: Reply, source: { workspaceRoot: workspace.root, file } }));
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('evaluate', () => {
    test('answers each config from its own modules through one pool and names the workspace files each loaded', async ({ workspace, evaluateConfig }) => {
        workspace.write({ 'a/data.json': '{ "value": 1 }', 'a/config.mjs': dataConfig('a'), 'b/data.json': '{ "value": 2 }', 'b/config.mjs': dataConfig('b') });

        const answers = [await evaluateConfig('a/config.mjs'), await evaluateConfig('b/config.mjs')];

        expect(answers).toStrictEqual([
            { label: 'a', value: 1, loaded: ['a/config.mjs', 'a/data.json'] },
            { label: 'b', value: 2, loaded: ['b/config.mjs', 'b/data.json'] },
        ]);
    });

    test.for([
        { case: 'a config and the data it imports', config: dataConfig('first'), edited: { 'a/config.mjs': dataConfig('later'), 'a/data.json': '{ "value": 73 }' }, labels: ['first', 'later'], loaded: ['a/config.mjs', 'a/data.json'] },
        { case: 'a module below one an unchanged config imports', config: "import data from './between.mjs';\n\nexport default () => ({ label: 'kept', value: data.value });\n", edited: { 'a/data.json': '{ "value": 73 }' }, labels: ['kept', 'kept'], loaded: ['a/config.mjs', 'a/between.mjs', 'a/data.json'] },
    ])('answers anew after an edit of $case that keeps its size and time', async ({ config, edited, labels, loaded }, { workspace, evaluateConfig }) => {
        const evaluateWritten = (files: Record<string, string>) => {
            workspace.write(files);
            Object.keys(files).forEach((file) => {
                utimesSync(join(workspace.root, file), 1000, 1000);
            });
            return evaluateConfig('a/config.mjs');
        };

        const answers = [await evaluateWritten({ 'a/data.json': '{ "value": 19 }', 'a/between.mjs': "export { default } from './data.json' with { type: 'json' };\n", 'a/config.mjs': config }), await evaluateWritten(edited)];

        expect(answers).toStrictEqual([
            { label: labels[0], value: 19, loaded },
            { label: labels[1], value: 73, loaded },
        ]);
    });

    test('names neither installed packages nor modules outside the workspace among the files a config loaded', async ({ workspace, evaluateConfig, scratch }) => {
        const outside = join(scratch('evaluate-outside-'), 'shared.mjs');
        workspace.write({ 'node_modules/dep/package.json': '{ "name": "dep", "type": "module", "exports": "./index.mjs" }', 'node_modules/dep/index.mjs': 'export const value = 2;\n', 'a/local.mjs': 'export const label = "local";\n' });
        workspace.write({ 'a/config.mjs': `import { value } from 'dep';\nimport { label } from './local.mjs';\nimport { offset } from ${Formatter.formatJson(pathToFileURL(outside).href)};\n\nexport default () => ({ label, value: value + offset });\n` });
        writeFileSync(outside, 'export const offset = 1;\n');

        await expect(evaluateConfig('a/config.mjs')).resolves.toStrictEqual({ label: 'local', value: 3, loaded: ['a/config.mjs', 'a/local.mjs'] });
    });

    test('evaluates a config again under changed variables, and a variable one config sets reaches no other', async ({ workspace }) => {
        workspace.write({
            'variables.mjs':
                "import { pathToFileURL } from 'node:url';\n\nexport const handle = async ({ entry, mutate }) => {\n    const { default: seen } = await import(pathToFileURL(entry).href);\n    const leaked = process.env.WORKER_LEAK ?? 'clean';\n    process.env.WORKER_LEAK = mutate ? 'leaked' : leaked;\n    return { label: `${seen}:${leaked}`, value: 1 };\n};\n",
            'a/#100% ready.mjs': "export default process.env.WORKER_STAGE ?? 'unset';\n",
        });
        const run = (task: Record<string, unknown>) => Effect.runPromise(evaluate({ module: pathToFileURL(join(workspace.root, 'variables.mjs')).href, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/#100% ready.mjs' }, task }));

        vi.stubEnv('WORKER_STAGE', 'first');
        const first = await run({ mutate: true });
        vi.stubEnv('WORKER_STAGE', 'second');
        const second = await run({ mutate: false });

        expect([first.label, second.label, process.env['WORKER_LEAK']]).toStrictEqual(['first:clean', 'second:clean', undefined]);
    });

    test.for([
        { case: 'exports no function', worker: 'export const other = 1;\n', reason: /exports no function$/v },
        { case: 'throws', worker: "export const handle = () => {\n    throw new Error('config refused');\n};\n", reason: /^config refused$/v },
        { case: 'rejects', worker: "export const handle = () => Promise.reject(new Error('config refused'));\n", reason: /^config refused$/v },
    ])('fails naming the config where its worker $case', async ({ worker, reason }, { workspace }) => {
        workspace.write({ 'refusing.mjs': worker, 'a/config.mjs': 'export default {};\n' });

        const failure = await Effect.runPromise(evaluate({ module: pathToFileURL(join(workspace.root, 'refusing.mjs')).href, reply: Reply, source: { workspaceRoot: workspace.root, file: 'a/config.mjs' } }))
            .then(() => undefined)
            .catch((error: unknown) => error);

        expect([matchError(reason)(failure), matchError(/^a\/config\.mjs$/v)(failure)]).toStrictEqual([true, true]);
    });
});
