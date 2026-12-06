import { existsSync, readFileSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import { createNodes } from '@rasm/nx-vitest';
import { execute } from '@rasm/nx-vitest/executors/test';
import { taskTimes } from '@rasm/testing/nx';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { it } from '#/installed';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"repo","type":"module","workspaces":["libs/*","packages/*"]}' };
const REFUSAL = 'Vitest received --browser flag, but no project had a browser configuration.';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('test--vitest runs', () => {
    const passing = "import { expect, test } from 'vitest';\n\ntest('holds', () => expect(1 + 1).toBe(2));\n";

    it.for([
        { case: 'no plugin options', options: undefined },
        { case: 'outputPath', options: { outputPath: '.artifacts/vitest/{projectName}' } },
    ])('writes every file of a run under the declared outputs, with $case', async ({ options: settings }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/sum.test.ts': passing }).graph({ createNodes }, settings);
        const before = workspace.files();

        const result = await workspace.execute(execute, graph, 'a', 'test--vitest');

        const written = workspace.files().difference(before);
        const caches = [...written].filter((file) => basename(file) === 'CACHEDIR.TAG').map(dirname);
        const undeclared = workspace
            .files(...caches)
            .difference(before)
            .difference(workspace.cached(graph, 'a', 'test--vitest'));

        expect(result).toMatchObject({ success: true });
        expect([...undeclared]).toStrictEqual([]);
    });

    it.for([
        { case: 'the other project gets its target from the same config', other: {} },
        { case: 'the other project has its own config', other: { 'packages/b/vitest.config.ts': 'export default {};\n' } },
    ])('runs only the Vitest project of the package its task names when $case', async ({ other }, { workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
                'packages/a/package.json': '{"name":"a","type":"module"}',
                'packages/a/a.test.ts': passing,
                'packages/b/package.json': '{"name":"b","type":"module"}',
                'packages/b/b.test.ts': "import { writeFileSync } from 'node:fs';\nimport { test } from 'vitest';\n\ntest('records its run', () => writeFileSync('b-ran', ''));\n",
                ...other,
            })
            .graph({ createNodes });

        const result = await workspace.execute(execute, graph, 'a', 'test--vitest');

        expect(result).toMatchObject({ success: true });
        expect(existsSync(join(workspace.root, 'b-ran'))).toBe(false);
    });

    it('returns the test result of a standalone configuration with a root outside its package', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': "export default { root: '../../suite' };\n",
                'suite/sum.test.ts': passing,
            })
            .graph({ createNodes });

        await expect(workspace.execute(execute, graph, 'a', 'test--vitest')).resolves.toMatchObject({ success: true });
    });

    it.for([
        { case: 'false', test: '{ passWithNoTests: false }', success: false },
        { case: 'unset', test: '{}', success: false },
        { case: 'true', test: '{ passWithNoTests: true }', success: true },
    ])('decides a run finding no test file from passWithNoTests $case', async ({ test, success }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': `export default { test: ${test} };\n` }).graph({ createNodes });

        await expect(workspace.execute(execute, graph, 'a', 'test--vitest')).resolves.toMatchObject({ success });
    });

    it.for([
        { case: 'fails where an import duration limit fails', success: false, stray: '', test: '{ experimental: { importDurations: { failOnDanger: true, thresholds: { danger: 0 } } } }' },
        { case: 'fails where a global teardown throws', success: false, stray: '', test: "{ globalSetup: './global.ts' }" },
        { case: 'passes where the configuration ignores the unhandled errors', success: true, stray: "void Promise.reject(new Error('stray')); ", test: '{ dangerouslyIgnoreUnhandledErrors: true }' },
    ])('$case while every test passes, as vitest run exits', async ({ test, stray, success }, { workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': `export default { test: ${test} };\n`,
                'libs/a/global.ts': "export const teardown = () => { throw new Error('torn'); };\n",
                'libs/a/math.ts': 'export const double = (value: number) => value * 2;\n',
                'libs/a/math.test.ts': `import { expect, test } from 'vitest';\nimport { double } from './math.ts';\n\ntest('doubles', () => { ${stray}expect(double(2)).toBe(4); });\n`,
            })
            .graph({ createNodes });

        await expect(workspace.execute(execute, graph, 'a', 'test--vitest')).resolves.toMatchObject({ success });
    });

    it('states the error a test file fails to load with', async ({ workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/sum.test.ts': "throw new Error('absent fixture');\n" }).graph({ createNodes });

        await expect(workspace.batch(execute, graph, ['a'], 'test--vitest')).resolves.toMatchObject({ 'a:test--vitest': { success: false, terminalOutput: expect.stringContaining('absent fixture') as unknown } });
    });

    it('prints the reason Vitest refuses to start a task run outside a batch', async ({ workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/sum.test.ts': passing }).graph({ createNodes });
        const log = vi.spyOn(console, 'log');

        const result = await workspace.execute(execute, graph, 'a', 'test--vitest', undefined, { __unparsed__: ['--browser'] });

        expect(result).toMatchObject({ success: false });
        expect(log).toHaveBeenCalledWith(expect.stringContaining(REFUSAL));
    });
});

describe('batched test--vitest tasks', () => {
    it('runs every task of one configuration in one Vitest run, deciding each from its own projects and writing its attachments to its own folder', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'vitest.config.ts': "export default { test: { projects: ['packages/*'], reporters: ['default', './counted.ts'] } };\n",
                'counted.ts': "import { appendFileSync } from 'node:fs';\n\nexport default class { onInit() { appendFileSync('runs.log', 'run\\n'); } }\n",
                'packages/a/package.json': '{"name":"a","type":"module"}',
                'packages/a/note.txt': 'a',
                'packages/a/a.test.ts': "import { expect, test } from 'vitest';\n\ntest('holds', async ({ annotate }) => { await annotate('kept', { path: 'note.txt' }); expect(1).toBe(1); });\n",
                'packages/b/package.json': '{"name":"b","type":"module"}',
                'packages/b/b.test.ts': "import { expect, test } from 'vitest';\n\ntest('breaks', () => { void Promise.reject(new Error('stray')); expect(1).toBe(2); });\n",
            })
            .graph({ createNodes }, { outputPath: '.artifacts/vitest/{projectName}' });

        const results = await workspace.batch(execute, graph, ['a', 'b'], 'test--vitest');

        expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'a:test--vitest': true, 'b:test--vitest': false });
        expect([results['a:test--vitest']?.terminalOutput.includes('stray'), results['b:test--vitest']?.terminalOutput.includes('FAIL b b.test.ts > breaks'), results['b:test--vitest']?.terminalOutput.includes('unhandled error')]).toStrictEqual([false, true, true]);
        expect(readFileSync(join(workspace.root, 'runs.log'), 'utf-8')).toBe('run\n');
        expect([...workspace.files()].flatMap((file) => (file.startsWith('.artifacts/') ? [dirname(file)] : []))).toStrictEqual(['.artifacts/vitest/a/attachments']);
    });

    it('stamps each task with the span Vitest states for its own test modules, inside the run, a task with no module taking the span of the run', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
                'packages/a/package.json': '{"name":"a","type":"module"}',
                'packages/a/a.test.ts': "import { expect, test } from 'vitest';\n\ntest('waits', async () => { await new Promise((resolve) => setTimeout(resolve, 300)); expect(1).toBe(1); });\n",
                'packages/b/package.json': '{"name":"b","type":"module"}',
            })
            .graph({ createNodes });
        const before = vi.getRealSystemTime();

        const results = await workspace.batch(execute, graph, ['a', 'b'], 'test--vitest');

        const after = vi.getRealSystemTime();

        expect(results).toStrictEqual({ 'a:test--vitest': taskTimes(before, after), 'b:test--vitest': taskTimes(before, after) });
        expect([(results['a:test--vitest']?.endTime ?? 0) - (results['a:test--vitest']?.startTime ?? 0) >= 300, (results['a:test--vitest']?.startTime ?? 0) > (results['b:test--vitest']?.startTime ?? Infinity)]).toStrictEqual([true, true]);
    });

    it('fails every task of a run Vitest refuses to start, each with the reason Vitest gives', async ({ workspace }) => {
        const holds = "import { expect, test } from 'vitest';\n\ntest('holds', () => expect(1).toBe(1));\n";
        const graph = await workspace
            .write({
                ...ROOT,
                'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
                'packages/a/package.json': '{"name":"a","type":"module"}',
                'packages/a/a.test.ts': holds,
                'packages/b/package.json': '{"name":"b","type":"module"}',
                'packages/b/b.test.ts': holds,
            })
            .graph({ createNodes });

        const results = await workspace.batch(execute, graph, ['a', 'b'], 'test--vitest', { __unparsed__: ['--browser'] });

        expect(Record.map(results, ({ success, terminalOutput }) => [success, terminalOutput.includes(REFUSAL)])).toStrictEqual({ 'a:test--vitest': [false, true], 'b:test--vitest': [false, true] });
    });
});
