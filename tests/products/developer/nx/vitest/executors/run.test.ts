import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import plugin from '@rasm/nx-vitest';
import { runExecutor } from '@rasm/nx-vitest/executors/run/executor';
import { Formatter, Record } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/vitest-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const suite = (body: string) => `import { expect, test } from 'vitest';\n\n${body}\n`;

const ROOT = { 'package.json': '{"name":"repo","type":"module","workspaces":["libs/*","packages/*"]}' };
const A = { ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}' };
const MATH = { 'libs/a/math.ts': 'export const double = (value: number) => value * 2;\n', 'libs/a/math.test.ts': `import { double } from './math.ts';\n${suite("test('doubles', () => expect(double(2)).toBe(4));")}` };
const PASSING = suite("test('holds', () => expect(1 + 1).toBe(2));");
const REFUSAL = 'Vitest received --browser flag, but no project had a browser configuration.';

const RECORDED = {
    ...ROOT,
    'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
    ...Record.fromEntries(
        ['a', 'b'].flatMap((name) => [
            [`packages/${name}/package.json`, Formatter.formatJson({ name, type: 'module' })] as const,
            [`packages/${name}/${name}.test.ts`, `import { writeFileSync } from 'node:fs';\nimport { test } from 'vitest';\n\ntest('runs', () => writeFileSync(new URL('../../${name}-ran', import.meta.url), '${name}'));\n`] as const,
        ]),
    ),
};

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { case: 'Vitest configuration', options: undefined, directory: 'attachments' },
    { case: 'plugin outputPath', options: { outputPath: '.artifacts/vitest/{projectName}' }, directory: join('.artifacts', 'vitest', 'a', 'attachments') },
])('includes the attachment written under the $case in Nx outputs', async ({ options, directory }, { workspace }) => {
    const evidence = 'measurement: 17\n';
    const graph = await workspace
        .write({
            ...A,
            'libs/a/vitest.config.ts': "export default { test: { attachmentsDir: '../../attachments' } };\n",
            'libs/a/evidence.txt': evidence,
            'libs/a/sum.test.ts': "import { test } from 'vitest';\n\ntest('records evidence', async ({ annotate }) => { await annotate('measurement', { path: 'evidence.txt' }); });\n",
        })
        .graph(plugin, options);
    const task = { graph, project: 'a', target: 'test' };

    const result = await workspace.execute(runExecutor, task);
    const attachments = [...workspace.files()].filter((file) => dirname(file) === directory);

    expect(result).toMatchObject({ success: true });
    expect(attachments.map((file) => readFileSync(join(workspace.root, file), 'utf-8'))).toStrictEqual([evidence]);
    expect([...workspace.cached(task)].map((file) => readFileSync(join(workspace.root, file), 'utf-8'))).toStrictEqual([evidence]);
});

test('runs only Vitest project of package its task names when other project gets target from same config', async ({ workspace }) => {
    const graph = await workspace.write(RECORDED).graph(plugin);

    const result = await workspace.execute(runExecutor, { graph, project: 'a', target: 'test' });

    expect(result).toMatchObject({ success: true });
    expect(readFileSync(join(workspace.root, 'a-ran'), 'utf-8')).toBe('a');
    expect(existsSync(join(workspace.root, 'b-ran'))).toBe(false);
});

test('keeps the package as the working directory when the suite lives outside it', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...A,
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

    await expect(workspace.execute(runExecutor, { graph, project: 'a', target: 'test' })).resolves.toMatchObject({ success: true });
});

test.for([
    { outcome: 'fails an empty task even when the configuration allows an empty run', config: '{ passWithNoTests: true }', files: {}, words: [], output: '' },
    { outcome: 'refuses a focused test under --allowOnly', config: '{}', files: { 'libs/a/sum.test.ts': suite("test.only('holds', () => expect(2 + 3).toBe(5));") }, words: ['--allowOnly'], output: 'Unexpected .only modifier' },
    { outcome: 'writes no snapshot under --update', config: '{}', files: { 'libs/a/sum.test.ts': suite("test('holds', () => expect('value').toMatchSnapshot());") }, words: ['--update'], output: 'Snapshot `holds 1` mismatched' },
    { outcome: 'fails where an import duration limit fails', config: '{ experimental: { importDurations: { failOnDanger: true, thresholds: { danger: 0 } } } }', files: MATH, words: [], output: '' },
    { outcome: 'fails where a global teardown throws', config: "{ globalSetup: './global.ts' }", files: { ...MATH, 'libs/a/global.ts': "export const teardown = () => { throw new Error('torn'); };\n" }, words: [], output: '' },
    { outcome: 'states the error a test file fails to load with', config: '{}', files: { 'libs/a/sum.test.ts': "throw new Error('absent fixture');\n" }, words: [], output: 'absent fixture' },
    { outcome: 'fails a worker that emits passing results and exits unsuccessfully', config: "(process.once('beforeExit', () => { process.exitCode = 23; }), {})", files: { 'libs/a/sum.test.ts': PASSING }, words: [], output: 'Vitest runner did not exit successfully' },
])('$outcome', async ({ config, files, words, output }, { workspace }) => {
    const graph = await workspace.write({ ...A, 'libs/a/vitest.config.ts': `import process from 'node:process';\n\nexport default { test: ${config} };\n`, ...files }).graph(plugin);

    const { 'a:test': outcome } = await workspace.batch(runExecutor, { graph, projects: ['a'], target: 'test' }, { __unparsed__: words });

    expect([outcome?.success, outcome?.terminalOutput.includes(output)]).toStrictEqual([false, true]);
    expect(existsSync(join(workspace.root, 'libs/a/__snapshots__/sum.test.ts.snap'))).toBe(false);
});

test.for([
    { words: ['-t', 'adds'], outcome: { success: true, terminalOutput: '' } },
    { words: ['-t', 'later'], outcome: { success: false, terminalOutput: 'FAIL  sum.test.ts > sums > later\nTest skipped' } },
    { words: ['-t', 'absent'], outcome: { success: false, terminalOutput: 'No tests ran in libs/a/vitest.config.ts' } },
    { words: ['--tags-filter=quick'], outcome: { success: true, terminalOutput: '' } },
    { words: ['--tags-filter=slow'], outcome: { success: false, terminalOutput: 'No tests ran in libs/a/vitest.config.ts' } },
    { words: ['sum.test.ts:4'], outcome: { success: true, terminalOutput: '' } },
])('judges under $words the cases the filter selects, and none it leaves out', async ({ words, outcome }, { workspace }) => {
    const graph = await workspace
        .write({
            ...A,
            'libs/a/vitest.config.ts': "export default { test: { includeTaskLocation: true, tags: [{ name: 'quick' }, { name: 'slow' }] } };\n",
            'libs/a/sum.test.ts': "import { describe, expect, test } from 'vitest';\n\ndescribe('sums', () => {\n    test('adds', { tags: ['quick'] }, () => expect(1 + 1).toBe(2));\n    test('takes away', () => expect(1 - 1).toBe(2));\n    test.skip('later', { tags: ['slow'] }, () => expect(1).toBe(1));\n});\n",
        })
        .graph(plugin);

    await expect(workspace.batch(runExecutor, { graph, projects: ['a'], target: 'test' }, { __unparsed__: words })).resolves.toMatchObject({ 'a:test': outcome });
});

test('passes where the configuration ignores the unhandled errors of a passing test', async ({ workspace }) => {
    const graph = await workspace.write({ ...A, 'libs/a/vitest.config.ts': 'export default { test: { dangerouslyIgnoreUnhandledErrors: true } };\n', 'libs/a/sum.test.ts': suite("test('holds', () => { void Promise.reject(new Error('stray')); expect(1 + 1).toBe(2); });") }).graph(plugin);

    await expect(workspace.execute(runExecutor, { graph, project: 'a', target: 'test' })).resolves.toMatchObject({ success: true });
});

test('prints the reason Vitest refuses to start a task run outside a batch', async ({ workspace }) => {
    const graph = await workspace.write({ ...A, 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/sum.test.ts': PASSING }).graph(plugin);
    const log = vi.spyOn(console, 'log');

    const result = await workspace.execute(runExecutor, { graph, project: 'a', target: 'test' }, { __unparsed__: ['--browser'] });

    expect(result).toMatchObject({ success: false });
    expect(log).toHaveBeenCalledWith(expect.stringContaining(REFUSAL));
});

test('rejects a batch without project owners before either suite runs', async ({ workspace }) => {
    const graph = await workspace.write(RECORDED).graph(plugin);

    const results = await workspace.batch(runExecutor, { graph, projects: ['a', 'b'], target: 'test' }, { projects: [] });
    const unowned: unknown = expect.stringContaining('no Nx task owns Vitest projects a, b');

    expect(Record.map(results, ({ success, terminalOutput }) => ({ success, terminalOutput }))).toStrictEqual({ 'a:test': { success: false, terminalOutput: unowned }, 'b:test': { success: false, terminalOutput: unowned } });
    expect([existsSync(join(workspace.root, 'a-ran')), existsSync(join(workspace.root, 'b-ran'))]).toStrictEqual([false, false]);
});

test('isolates homes, errors and attachments across tasks sharing a configuration and replay seed', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...ROOT,
            'vitest.config.ts': "export default { test: { projects: ['packages/*'], reporters: ['default', './counted.ts'] } };\n",
            'counted.ts': "import { appendFileSync } from 'node:fs';\nimport { homedir } from 'node:os';\n\nexport default class { onInit() { appendFileSync('runs.log', homedir() + '\\n'); } }\n",
            'packages/a/package.json': '{"name":"a","type":"module"}',
            'packages/a/note.txt': 'a',
            'packages/a/a.test.ts': "import { expect, test } from 'vitest';\n\ntest('holds', async ({ annotate }) => { await annotate('kept', { path: 'note.txt' }); expect(1).toBe(1); });\n",
            'packages/b/package.json': '{"name":"b","type":"module"}',
            'packages/b/b.test.ts': "import { expect, test } from 'vitest';\n\ntest('breaks', () => { void Promise.reject(new Error('stray')); expect(1).toBe(2); });\n",
        })
        .graph(plugin, { outputPath: '.artifacts/vitest/{projectName}' });

    const results = await workspace.batch(runExecutor, { graph, projects: ['a', 'b'], target: 'test' }, { seed: 7 });

    expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'a:test': true, 'b:test': false });
    expect([results['a:test']?.terminalOutput.includes('stray'), results['b:test']?.terminalOutput.includes('b.test.ts > breaks'), results['b:test']?.terminalOutput.includes('stray')]).toStrictEqual([false, true, true]);
    expect(new Set(readFileSync(join(workspace.root, 'runs.log'), 'utf-8').trim().split('\n')).size).toBe(2);
    expect([...workspace.files()].flatMap((file) => (file.startsWith('.artifacts/') ? [dirname(file)] : []))).toStrictEqual(['.artifacts/vitest/a/attachments']);
});

test('reports the measured span of a test and the lifetime of a child with no tests', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...ROOT,
            'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
            'packages/a/package.json': '{"name":"a","type":"module"}',
            'packages/a/a.test.ts':
                "import { writeFileSync } from 'node:fs';\nimport { setTimeout } from 'node:timers/promises';\nimport { test } from 'vitest';\n\ntest('waits', async () => { const start = performance.now(); await setTimeout(50); writeFileSync(new URL('../../waited', import.meta.url), String(performance.now() - start)); });\n",
            'packages/b/package.json': '{"name":"b","type":"module"}',
        })
        .graph(plugin);
    const before = vi.getRealSystemTime();

    const results = await workspace.batch(runExecutor, { graph, projects: ['a', 'b'], target: 'test' });
    const after = vi.getRealSystemTime();

    expect(Record.map(results, ({ startTime = 0, endTime = 0 }) => [before, startTime, endTime, after].filter((time, index, times) => time < (times[index - 1] ?? time)))).toStrictEqual({ 'a:test': [], 'b:test': [] });
    expect((results['a:test']?.endTime ?? 0) - (results['a:test']?.startTime ?? 0)).toBeGreaterThanOrEqual(Math.floor(Number(readFileSync(join(workspace.root, 'waited'), 'utf-8'))));
    expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'a:test': true, 'b:test': false });
});

test('fails every task of a run Vitest refuses to start, each with the reason Vitest gives', async ({ workspace }) => {
    const graph = await workspace
        .write({ ...ROOT, 'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n", 'packages/a/package.json': '{"name":"a","type":"module"}', 'packages/a/a.test.ts': PASSING, 'packages/b/package.json': '{"name":"b","type":"module"}', 'packages/b/b.test.ts': PASSING })
        .graph(plugin);

    const results = await workspace.batch(runExecutor, { graph, projects: ['a', 'b'], target: 'test' }, { __unparsed__: ['--browser'] });

    expect(Record.map(results, ({ success, terminalOutput }) => [success, terminalOutput.includes(REFUSAL)])).toStrictEqual({ 'a:test': [false, true], 'b:test': [false, true] });
});
