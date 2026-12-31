import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { codegenExecutor } from '@rasm/nx/executors/codegen/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Number, Option, Record } from 'effect';
import { expect, vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const NIX = `printf '%s\\n' "$*" >> nix.log
for argument do
    case "$argument" in
        *#broken) echo 'error: recipe of broken failed' >&2; exit 1 ;;
        *#*) printf '%s\\n' "$PWD/store/\${argument#*#}" ;;
    esac
done > nix.outputs
jq -Rn '[inputs | { outputs: { out: . } }]' < nix.outputs`;

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('runCodegen', ({ workspace }) => async (modules: Readonly<Record<string, { readonly module: string; readonly outputs: readonly string[]; readonly after?: string }>>, files: Readonly<Record<string, string>> = {}) => {
    const sources = Record.map(
        Record.mapKeys(modules, (name) => `libs/${name}/codegen.ts`),
        ({ module }) => module,
    );

    const manifests = Record.map(modules, ({ outputs, after }, name) =>
        Formatter.formatJson({ name, targets: { codegen: { executor: 'nx:noop', cache: true, options: { generators: [{ module: `./libs/${name}/codegen.ts` }] }, outputs: outputs.map((output) => `{projectRoot}/${output}`), ...(after !== undefined && { dependsOn: [{ projects: [after], target: 'codegen' }] }) } } }),
    );

    const graph = await workspace
        .install(import.meta.resolve('effect/package.json'))
        .write({ 'package.json': '{ "type": "module" }', ...files, ...sources, ...Record.mapKeys(manifests, (name) => `libs/${name}/project.json`) })
        .graph({});

    return workspace.batch(codegenExecutor, { graph, projects: Option.getOrThrow(Option.liftPredicate(Record.keys(modules), Array.isArrayNonEmpty)), target: 'codegen' });
});

// --- [TESTS] ---------------------------------------------------------------------------

test('publishes text, bytes, a folder in place of its earlier files, and what a generator staged', async ({ workspace, runCodegen }) => {
    const module = `import { Effect, FileSystem } from 'effect';
const read = ({ names }) => FileSystem.FileSystem.use((fs) => Effect.map(fs.readFileString(names), (text) => Object.fromEntries(text.trim().split(' ').map((name) => ['tables/' + name + '.txt', name]))));
const stage = (_, folder) => FileSystem.FileSystem.use((fs) => Effect.andThen(fs.makeDirectory(folder + '/staged'), fs.writeFileString(folder + '/staged/tool.txt', 'tool')));
export default { 'note.txt': { make: () => Effect.succeed('note') }, 'mask.bin': { make: () => Effect.succeed(new Uint8Array([0, 255, 10])) }, languages: { sources: { names: { file: 'names.txt' } }, make: read }, staged: { make: stage } };
`;

    const results = await runCodegen({ lib: { module, outputs: ['note.txt', 'mask.bin', 'languages', 'staged'] } }, { 'libs/lib/names.txt': 'fa de\n', 'libs/lib/languages/tables/retired.txt': 'retired' });

    const pathOf = (path: string) => join(workspace.root, 'libs/lib', path);

    expect(results).toStrictEqual({ 'lib:codegen': { success: true, terminalOutput: '' } });
    expect(readFileSync(pathOf('note.txt'), 'utf-8')).toBe('note');
    expect([...readFileSync(pathOf('mask.bin'))]).toStrictEqual([0, 255, 10]);
    expect(readdirSync(pathOf('languages/tables')).toSorted()).toStrictEqual(['de.txt', 'fa.txt']);
    expect(readFileSync(pathOf('staged/tool.txt'), 'utf-8')).toBe('tool');
});

test.for([
    { fault: 'fails', second: "Effect.fail(new Cause.UnknownError(undefined, 'no layout of second'))", message: 'no layout of second' },
    { fault: 'stages no file', second: 'Effect.void', message: 'second.txt' },
    { fault: 'does not load', second: 'missing(', message: 'Unexpected' },
])('leaves every output of a task as it was once a generator $fault, and publishes the task beside it', async ({ second, message }, { workspace, runCodegen }) => {
    const results = await runCodegen(
        {
            broken: { module: `import { Cause, Effect } from 'effect';\nexport default { 'first.txt': { make: () => Effect.succeed('new') }, 'second.txt': { make: () => ${second} } };\n`, outputs: ['first.txt', 'second.txt'] },
            whole: { module: "import { Effect } from 'effect';\nexport default { 'first.txt': { make: () => Effect.succeed('new') } };\n", outputs: ['first.txt'] },
        },
        { 'libs/broken/first.txt': 'old', 'libs/whole/first.txt': 'old' },
    );

    const reported: unknown = expect.stringContaining(message);

    expect(results).toStrictEqual({ 'broken:codegen': { success: false, terminalOutput: reported }, 'whole:codegen': { success: true, terminalOutput: '' } });
    expect(['broken', 'whole'].map((name) => readFileSync(join(workspace.root, 'libs', name, 'first.txt'), 'utf-8'))).toStrictEqual(['old', 'new']);
    expect(existsSync(join(workspace.root, 'libs/broken/second.txt'))).toBe(false);
});

test('builds the flake packages of a batch in one evaluation', async ({ workspace, runCodegen }) => {
    workspace.commands({ nix: NIX });

    const results = await runCodegen(
        {
            ada: { module: "export default { dist: { source: { package: 'tables', inputs: ['flake'] } } };\n", outputs: ['dist'] },
            bo: { module: "export default { dist: { source: { package: 'glyphs', inputs: ['flake'], system: 'x86_64-linux' } }, copy: { source: { package: 'tables', inputs: ['flake'] } } };\n", outputs: ['dist', 'copy'] },
        },
        { 'store/tables/dist/a.txt': 'tables', 'store/tables/copy/a.txt': 'copied', 'store/packages.x86_64-linux.glyphs/dist/a.txt': 'glyphs' },
    );

    expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'ada:codegen': true, 'bo:codegen': true });
    expect(['ada/dist', 'bo/dist', 'bo/copy'].map((folder) => readFileSync(join(workspace.root, 'libs', folder, 'a.txt'), 'utf-8'))).toStrictEqual(['tables', 'glyphs', 'copied']);
    expect(readFileSync(join(workspace.root, 'nix.log'), 'utf-8').trim().split('\n')).toHaveLength(1);
});

test('fails the tasks of a broken package alone, with the message of its build', async ({ workspace, runCodegen }) => {
    workspace.commands({ nix: NIX });

    const results = await runCodegen(
        { ada: { module: "export default { dist: { source: { package: 'tables', inputs: ['flake'] } } };\n", outputs: ['dist'] }, bo: { module: "export default { dist: { source: { package: 'broken', inputs: ['flake'] } } };\n", outputs: ['dist'] } },
        { 'store/tables/dist/a.txt': 'tables' },
    );

    const reported: unknown = expect.stringContaining('recipe of broken failed');

    expect(results).toStrictEqual({ 'ada:codegen': { success: true, terminalOutput: '' }, 'bo:codegen': { success: false, terminalOutput: reported } });
    expect(readFileSync(join(workspace.root, 'libs/ada/dist/a.txt'), 'utf-8')).toBe('tables');
});

test.for(['libs/lib/node_modules', 'node_modules'])('runs tools on a private copy of their tree, with the packages of %s beside it', async (packages, { workspace, runCodegen }) => {
    const results = await runCodegen(
        { lib: { module: "export default { dist: { source: { file: 'tree' }, commands: [['node', 'build.mjs', 'a'], ['node', 'build.mjs', 'b']] } };\n", outputs: ['dist'] } },
        {
            [`${packages}/dep/package.json`]: '{ "name": "dep", "type": "module", "exports": "./index.js" }',
            [`${packages}/dep/index.js`]: "export const dep = 'dep';\n",
            'libs/lib/tree/build.mjs': "import { appendFileSync, mkdirSync } from 'node:fs';\nimport { dep } from 'dep';\nmkdirSync('dist', { recursive: true });\nappendFileSync('dist/index.js', process.argv[2] + dep);\n",
        },
    );

    expect(results).toStrictEqual({ 'lib:codegen': { success: true, terminalOutput: '' } });
    expect(readFileSync(join(workspace.root, 'libs/lib/dist/index.js'), 'utf-8')).toBe('adepbdep');
    expect(readdirSync(join(workspace.root, 'libs/lib/tree'))).toStrictEqual(['build.mjs']);
});

test.for([
    { source: { project: 'maker', target: 'codegen' }, outputFiles: ['made.txt'] },
    { source: { project: 'maker', target: 'codegen', output: 'made.txt' }, outputFiles: ['made.txt', 'notes.txt'] },
])('reads $source of $outputFiles in the same batch once it is published', async ({ source, outputFiles }, { workspace, runCodegen }) => {
    await runCodegen(
        {
            reader: { module: `import { Effect, FileSystem } from 'effect';\nexport default { 'copy.txt': { sources: { made: ${Formatter.formatJson(source)} }, make: ({ made }) => FileSystem.FileSystem.use((fs) => fs.readFileString(made)) } };\n`, outputs: ['copy.txt'], after: 'maker' },
            maker: { module: `import { Effect } from 'effect';\nexport default { 'made.txt': { make: () => Effect.delay(Effect.succeed('new'), '100 millis') }, ...(${outputFiles.length > 1} && { 'notes.txt': { make: () => Effect.succeed('notes') } }) };\n`, outputs: outputFiles },
        },
        { 'libs/maker/made.txt': 'old' },
    );

    expect(readFileSync(join(workspace.root, 'libs/reader/copy.txt'), 'utf-8')).toBe('new');
});

test('makes no more outputs at once than the run has slots, over every task of a batch', async ({ workspace, runCodegen }) => {
    const log = join(workspace.root, 'made.log');
    const command = ['sh', '-c', `echo + >> '${log}'; sleep 1; echo made > made; echo - >> '${log}'`];
    const outputs = ['a/made', 'b/made'];
    const module = `export default Object.fromEntries(${Formatter.formatJson(outputs)}.map((output) => [output, { source: { file: 'tree' }, commands: [${Formatter.formatJson(['mkdir', '-p', 'a', 'b'])}, ${Formatter.formatJson(command)}, ['cp', 'made', output]] }]));\n`;
    vi.stubEnv('NX_PARALLEL', '2');

    const results = await runCodegen({ one: { module, outputs }, two: { module, outputs } }, { 'libs/one/tree/kept': '', 'libs/two/tree/kept': '' });
    const running = Array.scan(readFileSync(log, 'utf-8').trim().split('\n'), 0, (count, mark) => count + (mark === '+' ? 1 : -1));

    expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'one:codegen': true, 'two:codegen': true });
    expect(Array.max(running, Number.Order)).toBeLessThanOrEqual(2);
});

test('gives a task behind a failed one no result of its own, and runs the task beside them', async ({ workspace, runCodegen }) => {
    const making = (body: string) => `import { Cause, Effect } from 'effect';\nexport default { 'made.txt': { make: () => ${body} } };\n`;
    const results = await runCodegen({
        first: { module: making("Effect.fail(new Cause.UnknownError(undefined, 'no layout of first'))"), outputs: ['made.txt'] },
        behind: { module: making("Effect.succeed('behind')"), outputs: ['made.txt'], after: 'first' },
        beside: { module: making("Effect.succeed('beside')"), outputs: ['made.txt'] },
    });

    const reported: unknown = expect.stringContaining('no layout of first');

    expect({ results, written: ['first', 'behind', 'beside'].filter((name) => existsSync(join(workspace.root, 'libs', name, 'made.txt'))) }).toStrictEqual({ results: { 'first:codegen': { success: false, terminalOutput: reported }, 'beside:codegen': { success: true, terminalOutput: '' } }, written: ['beside'] });
});
