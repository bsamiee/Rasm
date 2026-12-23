import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { codegen } from '@rasm/nx/executors/codegen/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Option, Record } from 'effect';
import { expect } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const NIX = `printf '%s\\n' "$*" >> nix.log
index=0
while [ $# -gt 0 ]; do
    case "$1" in
        --out-link) link=$2; shift ;;
        .#broken) echo 'error: recipe of broken failed' >&2; exit 1 ;;
        .#*) ln -s "$PWD/store/\${1#.#}" "$link$([ $index -eq 0 ] || echo "-$index")"; index=$((index + 1)) ;;
    esac
    shift
done`;

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('generated', ({ workspace }) => async (modules: Readonly<Record<string, { readonly module: string; readonly outputs: readonly string[]; readonly after?: string }>>, files: Readonly<Record<string, string>> = {}) => {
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
    return workspace.batch(codegen, { graph, projects: Option.getOrThrow(Option.liftPredicate(Record.keys(modules), Array.isArrayNonEmpty)), target: 'codegen' });
});

// --- [TESTS] ---------------------------------------------------------------------------

test('publishes text, bytes, a folder in place of its earlier files, and what a generator staged', async ({ workspace, generated }) => {
    const module = `import { Effect, FileSystem } from 'effect';
const read = ({ names }) => FileSystem.FileSystem.use((fs) => Effect.map(fs.readFileString(names), (text) => Object.fromEntries(text.trim().split(' ').map((name) => ['tables/' + name + '.txt', name]))));
const stage = (_, folder) => FileSystem.FileSystem.use((fs) => Effect.andThen(fs.makeDirectory(folder + '/staged'), fs.writeFileString(folder + '/staged/tool.txt', 'tool')));
export default { 'note.txt': () => Effect.succeed('note'), 'mask.bin': () => Effect.succeed(new Uint8Array([0, 255, 10])), languages: [{ names: './names.txt' }, read], staged: stage };
`;

    const results = await generated({ lib: { module, outputs: ['note.txt', 'mask.bin', 'languages', 'staged'] } }, { 'libs/lib/names.txt': 'fa de\n', 'libs/lib/languages/tables/retired.txt': 'retired' });

    const at = (path: string) => join(workspace.root, 'libs/lib', path);

    expect(results).toStrictEqual({ 'lib:codegen': { success: true, terminalOutput: '' } });
    expect(readFileSync(at('note.txt'), 'utf-8')).toBe('note');
    expect([...readFileSync(at('mask.bin'))]).toStrictEqual([0, 255, 10]);
    expect(readdirSync(at('languages/tables')).toSorted()).toStrictEqual(['de.txt', 'fa.txt']);
    expect(readFileSync(at('staged/tool.txt'), 'utf-8')).toBe('tool');
});

test.for([
    { fault: 'fails', second: "Effect.fail(new Cause.UnknownError(undefined, 'no layout of second'))", message: 'no layout of second' },
    { fault: 'stages no file', second: 'Effect.void', message: 'second.txt' },
])('leaves every output of a task as it was once a generator $fault, and publishes the task beside it', async ({ second, message }, { workspace, generated }) => {
    const results = await generated(
        {
            broken: { module: `import { Cause, Effect } from 'effect';\nexport default { 'first.txt': () => Effect.succeed('new'), 'second.txt': () => ${second} };\n`, outputs: ['first.txt', 'second.txt'] },
            whole: { module: "import { Effect } from 'effect';\nexport default { 'first.txt': () => Effect.succeed('new') };\n", outputs: ['first.txt'] },
        },
        { 'libs/broken/first.txt': 'old', 'libs/whole/first.txt': 'old' },
    );

    const reported: unknown = expect.stringContaining(message);

    expect(results).toStrictEqual({ 'broken:codegen': { success: false, terminalOutput: reported }, 'whole:codegen': { success: true, terminalOutput: '' } });
    expect(['broken', 'whole'].map((name) => readFileSync(join(workspace.root, 'libs', name, 'first.txt'), 'utf-8'))).toStrictEqual(['old', 'new']);
    expect(existsSync(join(workspace.root, 'libs/broken/second.txt'))).toBe(false);
});

test('builds the flake packages of a batch in one evaluation', async ({ workspace, generated }) => {
    workspace.commands({ nix: NIX });

    const results = await generated(
        { ada: { module: "export default { dist: '.#tables' };\n", outputs: ['dist'] }, bo: { module: "export default { dist: '.#packages.x86_64-linux.glyphs', copy: '.#tables' };\n", outputs: ['dist', 'copy'] } },
        { 'store/tables/dist/a.txt': 'tables', 'store/tables/copy/a.txt': 'copied', 'store/packages.x86_64-linux.glyphs/dist/a.txt': 'glyphs' },
    );

    expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'ada:codegen': true, 'bo:codegen': true });
    expect(['ada/dist', 'bo/dist', 'bo/copy'].map((at) => readFileSync(join(workspace.root, 'libs', at, 'a.txt'), 'utf-8'))).toStrictEqual(['tables', 'glyphs', 'copied']);
    expect(readFileSync(join(workspace.root, 'nix.log'), 'utf-8').trim().split('\n')).toHaveLength(1);
});

test('fails the tasks of a broken package alone, with the message of its build', async ({ workspace, generated }) => {
    workspace.commands({ nix: NIX });

    const results = await generated({ ada: { module: "export default { dist: '.#tables' };\n", outputs: ['dist'] }, bo: { module: "export default { dist: '.#broken' };\n", outputs: ['dist'] } }, { 'store/tables/dist/a.txt': 'tables' });

    const reported: unknown = expect.stringContaining('recipe of broken failed');

    expect(results).toStrictEqual({ 'ada:codegen': { success: true, terminalOutput: '' }, 'bo:codegen': { success: false, terminalOutput: reported } });
    expect(readFileSync(join(workspace.root, 'libs/ada/dist/a.txt'), 'utf-8')).toBe('tables');
});

test('runs tools on a private copy of their tree, with the packages of the project beside it', async ({ workspace, generated }) => {
    const results = await generated(
        { lib: { module: "export default { dist: ['./tree', ['node', 'build.mjs', 'a'], ['node', 'build.mjs', 'b']] };\n", outputs: ['dist'] } },
        {
            'libs/lib/node_modules/dep/package.json': '{ "name": "dep", "type": "module", "exports": "./index.js" }',
            'libs/lib/node_modules/dep/index.js': "export const dep = 'dep';\n",
            'libs/lib/tree/build.mjs': "import { appendFileSync, mkdirSync } from 'node:fs';\nimport { dep } from 'dep';\nmkdirSync('dist', { recursive: true });\nappendFileSync('dist/index.js', process.argv[2] + dep);\n",
        },
    );

    expect(results).toStrictEqual({ 'lib:codegen': { success: true, terminalOutput: '' } });
    expect(readFileSync(join(workspace.root, 'libs/lib/dist/index.js'), 'utf-8')).toBe('adepbdep');
    expect(readdirSync(join(workspace.root, 'libs/lib/tree'))).toStrictEqual(['build.mjs']);
});

test.for([
    { made: 'maker:codegen', written: ['made.txt'] },
    { made: 'maker:codegen/made.txt', written: ['made.txt', 'notes.txt'] },
])('reads $made of $written in the same batch once it is published', async ({ made, written }, { workspace, generated }) => {
    await generated(
        {
            reader: { module: `import { Effect, FileSystem } from 'effect';\nexport default { 'copy.txt': [{ made: '${made}' }, ({ made }) => FileSystem.FileSystem.use((fs) => fs.readFileString(made))] };\n`, outputs: ['copy.txt'], after: 'maker' },
            maker: { module: `import { Effect } from 'effect';\nexport default { 'made.txt': () => Effect.delay(Effect.succeed('new'), '100 millis'), ...(${written.length > 1} && { 'notes.txt': () => Effect.succeed('notes') }) };\n`, outputs: written },
        },
        { 'libs/maker/made.txt': 'old' },
    );

    expect(readFileSync(join(workspace.root, 'libs/reader/copy.txt'), 'utf-8')).toBe('new');
});
