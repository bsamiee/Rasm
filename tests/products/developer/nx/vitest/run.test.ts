import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import plugin from '@rasm/nx-vitest';
import { run } from '@rasm/nx-vitest/executors/run/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { installVitest } from '#/installed';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"repo","type":"module","workspaces":["libs/*","packages/*"]}' };
const REFUSAL = 'Vitest received --browser flag, but no project had a browser configuration.';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    installVitest(workspace);
});

describe('test runs', () => {
    const passing = "import { expect, test } from 'vitest';\n\ntest('holds', () => expect(1 + 1).toBe(2));\n";

    it.for([
        { case: 'Vitest configuration', options: undefined, directory: 'attachments' },
        { case: 'plugin outputPath', options: { outputPath: '.artifacts/vitest/{projectName}' }, directory: join('.artifacts', 'vitest', 'a', 'attachments') },
    ])('includes the attachment written under the $case in Nx outputs', async ({ options, directory }, { workspace }) => {
        const evidence = 'measurement: 17\n';
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': "export default { test: { attachmentsDir: '../../attachments' } };\n",
                'libs/a/evidence.txt': evidence,
                'libs/a/sum.test.ts': "import { test } from 'vitest';\n\ntest('records evidence', async ({ annotate }) => { await annotate('measurement', { path: 'evidence.txt' }); });\n",
            })
            .graph(plugin, options);
        const task = { graph, project: 'a', target: 'test' };

        const result = await workspace.execute(run, task);
        const attachments = [...workspace.files()].filter((file) => dirname(file) === directory);

        expect(result).toMatchObject({ success: true });
        expect(attachments.map((file) => readFileSync(join(workspace.root, file), 'utf-8'))).toStrictEqual([evidence]);
        expect([...workspace.cached(task)].map((file) => readFileSync(join(workspace.root, file), 'utf-8'))).toStrictEqual([evidence]);
    });

    it('runs only Vitest project of package its task names when other project gets target from same config', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
                'packages/a/package.json': '{"name":"a","type":"module"}',
                'packages/a/a.test.ts': passing,
                'packages/b/package.json': '{"name":"b","type":"module"}',
                'packages/b/b.test.ts': "import { writeFileSync } from 'node:fs';\nimport { test } from 'vitest';\n\ntest('records its run', () => writeFileSync('b-ran', ''));\n",
            })
            .graph(plugin);

        const result = await workspace.execute(run, { graph, project: 'a', target: 'test' });

        expect(result).toMatchObject({ success: true });
        expect(existsSync(join(workspace.root, 'b-ran'))).toBe(false);
    });

    it('keeps the package as the working directory when the suite lives outside it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': "export default { root: '../../suite' };\n",
                'suite/directory.test.ts': `import { resolve } from 'node:path';
import { cwd, env } from 'node:process';
import { expect, test } from 'vitest';

test('resolves relative paths from the package', () => {
    const directory = resolve(import.meta.dirname, '../libs/a');
    expect([cwd(), env.PWD]).toEqual([directory, directory]);
});
`,
            })
            .graph(plugin);

        await expect(workspace.execute(run, { graph, project: 'a', target: 'test' })).resolves.toMatchObject({ success: true });
    });

    it.for([
        { case: 'false', test: '{ passWithNoTests: false }', success: false },
        { case: 'true', test: '{ passWithNoTests: true }', success: true },
    ])('decides a run finding no test file from passWithNoTests $case', async ({ test, success }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': `export default { test: ${test} };\n` }).graph(plugin);

        await expect(workspace.execute(run, { graph, project: 'a', target: 'test' })).resolves.toMatchObject({ success });
    });

    it.for([
        { flag: '--allowOnly', source: "test.only('holds', () => expect(2 + 3).toBe(5));", diagnostic: 'Unexpected .only modifier' },
        { flag: '--update', source: "test('holds', () => expect('value').toMatchSnapshot());", diagnostic: 'Snapshot `holds 1` mismatched' },
    ])('enforces the Nx test policy with $flag', async ({ flag, source, diagnostic }, { workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': 'export default {};\n',
                'libs/a/sum.test.ts': `import { expect, test } from 'vitest';\n\n${source}\n`,
            })
            .graph(plugin);

        const results = await workspace.batch(run, { graph, projects: ['a'], target: 'test' }, { __unparsed__: [flag] });

        expect(results['a:test']?.success).toBe(false);
        expect(results['a:test']?.terminalOutput).toContain(diagnostic);
        expect(existsSync(join(workspace.root, 'libs/a/__snapshots__/sum.test.ts.snap'))).toBe(false);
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
            .graph(plugin);

        await expect(workspace.execute(run, { graph, project: 'a', target: 'test' })).resolves.toMatchObject({ success });
    });

    it('states the error a test file fails to load with', async ({ workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/sum.test.ts': "throw new Error('absent fixture');\n" }).graph(plugin);

        const terminalOutput: unknown = expect.stringContaining('absent fixture');

        await expect(workspace.batch(run, { graph, projects: ['a'], target: 'test' })).resolves.toMatchObject({ 'a:test': { success: false, terminalOutput } });
    });

    it('prints the reason Vitest refuses to start a task run outside a batch', async ({ workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/sum.test.ts': passing }).graph(plugin);
        const log = vi.spyOn(console, 'log');

        const result = await workspace.execute(run, { graph, project: 'a', target: 'test' }, { __unparsed__: ['--browser'] });

        expect(result).toMatchObject({ success: false });
        expect(log).toHaveBeenCalledWith(expect.stringContaining(REFUSAL));
    });

    it('fails a worker that emits passing results and exits unsuccessfully', async ({ workspace }) => {
        vi.stubEnv('VITEST', 'true');
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': "import process from 'node:process';\n\nprocess.once('beforeExit', () => { process.exitCode = 23; });\nexport default {};\n",
                'libs/a/sum.test.ts': passing,
            })
            .graph(plugin);

        const results = await workspace.batch(run, { graph, projects: ['a'], target: 'test' });

        const outcome = results['a:test'];

        expect([outcome?.success, outcome?.terminalOutput.includes('Vitest runner did not exit successfully')]).toStrictEqual([false, true]);
    });
});

describe('batched test tasks', () => {
    it('rejects a batch without project owners before either suite runs', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
                'packages/a/package.json': '{"name":"a","type":"module"}',
                'packages/a/a.test.ts': "import { writeFileSync } from 'node:fs';\nimport { test } from 'vitest';\n\ntest('runs', () => writeFileSync('a-ran', ''));\n",
                'packages/b/package.json': '{"name":"b","type":"module"}',
                'packages/b/b.test.ts': "import { writeFileSync } from 'node:fs';\nimport { test } from 'vitest';\n\ntest('runs', () => writeFileSync('b-ran', ''));\n",
            })
            .graph(plugin);

        const results = await workspace.batch(run, { graph, projects: ['a', 'b'], target: 'test' }, { projects: [] });
        const refusal = 'no Nx task owns Vitest projects a, b';

        expect(Record.map(results, ({ success, terminalOutput }) => [success, terminalOutput.includes(refusal)])).toStrictEqual({ 'a:test': [false, true], 'b:test': [false, true] });
        expect([existsSync(join(workspace.root, 'a-ran')), existsSync(join(workspace.root, 'b-ran'))]).toStrictEqual([false, false]);
    });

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
            .graph(plugin, { outputPath: '.artifacts/vitest/{projectName}' });

        const results = await workspace.batch(run, { graph, projects: ['a', 'b'], target: 'test' });

        expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'a:test': true, 'b:test': false });
        expect([results['a:test']?.terminalOutput.includes('stray'), results['b:test']?.terminalOutput.includes('FAIL b b.test.ts > breaks'), results['b:test']?.terminalOutput.includes('unhandled error')]).toStrictEqual([false, true, true]);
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
            .graph(plugin);
        const before = vi.getRealSystemTime();

        const results = await workspace.batch(run, { graph, projects: ['a', 'b'], target: 'test' });

        const after = vi.getRealSystemTime();

        expect(results).toStrictEqual({ 'a:test': Workspace.taskTimes(before, after), 'b:test': Workspace.taskTimes(before, after) });
        expect([(results['a:test']?.endTime ?? 0) - (results['a:test']?.startTime ?? 0) >= 300, (results['a:test']?.startTime ?? 0) > (results['b:test']?.startTime ?? Infinity)]).toStrictEqual([true, true]);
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
            .graph(plugin);

        const results = await workspace.batch(run, { graph, projects: ['a', 'b'], target: 'test' }, { __unparsed__: ['--browser'] });

        expect(Record.map(results, ({ success, terminalOutput }) => [success, terminalOutput.includes(REFUSAL)])).toStrictEqual({ 'a:test': [false, true], 'b:test': [false, true] });
    });
});
