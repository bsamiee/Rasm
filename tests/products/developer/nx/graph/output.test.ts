import { createRequire } from 'node:module';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { workspaceRoot } from '@nx/devkit';
import { runProcess } from '@rasm/process/run';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Formatter, Record } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const plugins = createRequire(join(workspaceRoot, 'package.json'));
const EXECUTORS = Record.map(
    {
        cmake: '@rasm/nx-cpp/executors/cmake/executor#cmakeExecutor',
        cargo: '@rasm/nx-rust/executors/cargo/executor#cargoExecutor',
        check: '@rasm/nx-python/executors/run/executor#runExecutor',
        test: '@rasm/nx-vitest/executors/run/executor#runExecutor',
        build: '@rasm/nx-typescript/executors/build/executor#buildExecutor',
        dotnet: '@rasm/nx-dotnet/executors/build/executor#buildExecutor',
        style: '@rasm/nx-dotnet/executors/format/executor#formatExecutor',
    },
    (reference) => {
        const [module = '', name = ''] = reference.split('#');
        const implementation = `${plugins.resolve(module)}#${name}`;
        return { implementation, batchImplementation: implementation, preferBatch: true, schema: './schema.json' };
    },
);
const LOCK = Formatter.formatJson({ name: 'repository', lockfileVersion: 3, requires: true, packages: { '': { name: 'repository' } } });

const project = (name: string, executor: string, options: object, files: Record.ReadonlyRecord<string, string> = {}) => Record.mapKeys({ 'project.json': Formatter.formatJson({ name, metadata: { technologies: ['typescript'] }, targets: { say: { executor, options } } }), ...files }, (file) => `${name}/${file}`);
const cmake = (name: string, status: number) =>
    project(
        name,
        'said:cmake',
        { tree: '.', steps: [{ configure: 'default', build: ['build'] }], commands: [['cmake', '-E', 'cat', `${name}/command.txt`]] },
        {
            'CMakeLists.txt': `project(${name} LANGUAGES NONE)\nadd_custom_command(OUTPUT done COMMAND \${CMAKE_COMMAND} -E cat \${CMAKE_CURRENT_SOURCE_DIR}/step.txt COMMAND sh -c "exit ${status}" COMMAND \${CMAKE_COMMAND} -E touch done)\nadd_custom_target(${name} DEPENDS done)\n`,
            'step.txt': `said:${name}:step:\n`,
            'command.txt': `said:${name}:command:\n`,
        },
    );
const crate = (name: string) => project(name, 'said:cargo', { cwd: '.', commands: [{ args: ['build', '--message-format=json'] }], packages: { [name]: name }, ...(name === 'cargo-breaks' && { batchGroup: name }) }, { 'lib.rs': '' });
const checked = (name: string) => project(name, 'said:check', { project: '.', selection: [], locked: true, command: ['checker'], source: name }, { 'one.py': '' });
const suite = (name: string, body: string) =>
    project(
        name,
        'said:test',
        { config: `${name}/vitest.config.ts`, projects: [name] },
        { 'package.json': Formatter.formatJson({ name, type: 'module' }), 'vitest.config.ts': `export default { test: { name: '${name}', reporters: ['default'] } };\n`, 'one.test.ts': `import { test } from 'vitest';\n\ntest('says', () => { ${body} });\n` },
    );
const compiled = (name: string, value: string) => project(name, 'said:build', { compiler: 'typescript', solution: 'tsconfig.json', outDir: `out/${name}`, emitDeclarationOnly: true }, { 'package.json': Formatter.formatJson({ name }), 'index.ts': `export const held: 'held' = '${value}';\n` });
const compiledByMsbuild = (name: string) => project(name, 'said:dotnet', { project: `${name}/${name}.csproj`, command: ['build'] }, { [`${name}.csproj`]: '<Project />' });
const styled = (name: string) => project(name, 'said:style', { project: `${name}/${name}.csproj`, sources: [], nested: [], command: ['format'] });

const SAID = [
    'cmake:configure',
    'cmake-passes:step',
    'cmake-passes:command',
    'cmake-fails:step',
    'cargo-passes:diagnostic',
    'cargo-fails:diagnostic',
    'cargo-waits:diagnostic',
    'cargo-breaks:reason',
    'python-passes:finding',
    'python-fails:finding',
    'vitest-passes:log',
    'vitest-fails:error',
    'types-fails:diagnostic',
    'dotnet-passes:diagnostic',
    'dotnet-fails:diagnostic',
    'dotnet-refused:reason',
    'style-fails:finding',
    'style-breaks:reason',
].map((marker) => `said:${marker}:`);

const it = Workspace.it.extend('repository', ({ workspace }) =>
    workspace
        .install(import.meta.resolve('nx/package.json'), import.meta.resolve('vitest/package.json'), Workspace.typescript)
        .commands({
            cargo: `code=0
said() { printf '{"reason":"compiler-message","manifest_path":"%s/%s/Cargo.toml","message":{"level":"%s","rendered":"said:%s:diagnostic:\\\\n"}}\\n' "$PWD" "$1" "$2" "$1"; }
for word in "$@"; do case "$word" in
*#cargo-passes) said cargo-passes warning; printf '{"reason":"compiler-artifact","manifest_path":"%s/cargo-passes/Cargo.toml","target":{"kind":["lib"]}}\\n' "$PWD" ;;
*#cargo-waits) said cargo-waits warning ;;
*#cargo-fails) said cargo-fails error; code=101 ;;
*#cargo-breaks) echo said:cargo-breaks:reason: >&2; code=101 ;;
esac; done
[ $code = 0 ] || echo '{"reason":"build-finished","success":false}'
exit $code`,
            uv: `case "$1" in sync) exit 0 ;; esac
code=0
for word in "$@"; do case "$word" in
python-*) echo "$word/one.py:1: said:$word:finding:" ;;
esac; case "$word" in python-fails) code=1 ;; esac; done
exit $code`,
            dotnet: `[ "$1" = --version ] && exit 0
code=0
for path in $(printf '%s\\n' "$2" "$(cat "$2")" | grep -o '[^"]*\\.csproj' | sort -u); do name=\${path##*/}; name=\${name%.csproj}; case "$name" in
style-fails) echo "said:$name:finding: [$path]" >&2; code=2 ;;
style-breaks) echo "said:$name:reason:" >&2; code=1 ;;
dotnet-refused) echo "said:$name:reason:"; code=1; case "$2" in *batch.slnx) echo "said:$name:reason:" >&2 ;; esac ;;
dotnet-*) echo "said:$name:diagnostic:"; success=true; [ $name = dotnet-passes ] || { success=false; code=1; }; case "$2" in *batch.slnx) printf '{"project":"%s","success":%s,"terminalOutput":"said:%s:diagnostic:"}\\n' "$path" $success $name >&2 ;; esac ;;
esac; done
exit $code`,
        })
        .write({
            'node_modules/said/package.json': '{ "name": "said", "version": "0.1.0", "executors": "./executors.json" }',
            'node_modules/said/schema.json': '{ "type": "object" }',
            'node_modules/said/executors.json': Formatter.formatJson({ executors: EXECUTORS }),
            '.gitignore': '.bin\n.cache\nbuild\nnode_modules\nout\n',
            'nx.json': '{ "analytics": false }',
            'package.json': '{ "name": "repository", "private": true, "type": "module" }',
            'package-lock.json': LOCK,
            'uv.lock': '',
            'pyproject.toml': '[project]\nname = "repository"\nversion = "0.1.0"\n',
            'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }] }',
            'tsconfig.node.json': '{ "compilerOptions": { "composite": true, "types": [], "rootDir": "." }, "include": ["types-*/index.ts"] }',
            'CMakePresets.json': '{ "version": 10, "configurePresets": [{ "name": "default", "generator": "Ninja", "binaryDir": "${sourceDir}/build" }] }',
            'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.0)\nproject(repository LANGUAGES NONE)\nmessage(STATUS "said:cmake:configure:")\nadd_subdirectory(cmake-passes)\nadd_subdirectory(cmake-fails)\n',
            ...cmake('cmake-passes', 0),
            ...cmake('cmake-fails', 1),
            ...crate('cargo-passes'),
            ...crate('cargo-waits'),
            ...crate('cargo-fails'),
            ...crate('cargo-breaks'),
            ...checked('python-passes'),
            ...checked('python-fails'),
            ...suite('vitest-passes', "console.log(['said', 'vitest-passes', 'log', ''].join(':'));"),
            ...suite('vitest-fails', "throw new Error(['said', 'vitest-fails', 'error', ''].join(':'));"),
            ...compiled('types-passes', 'held'),
            ...compiled('types-fails', 'said:types-fails:diagnostic:'),
            ...compiledByMsbuild('dotnet-passes'),
            ...compiledByMsbuild('dotnet-fails'),
            ...compiledByMsbuild('dotnet-refused'),
            ...styled('style-fails'),
            ...styled('style-breaks'),
        }),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { launch: 'a batch of several tasks', selected: '*', flags: [], said: SAID },
    { launch: 'a batch of one task', selected: '*-fails', flags: [], said: SAID.filter((marker) => /-fails|configure/v.test(marker)) },
    { launch: 'a run outside a batch', selected: '*', flags: ['--batch=false'], said: SAID },
])('prints once what each task of $launch says, whether it passes or fails', async ({ selected, flags, said }, { repository }) => {
    const [file, args, { cwd, env }] = repository.spawned(execPath, [NX, 'run-many', '-t', 'say', '-p', selected, '--output-style=static', ...flags]);
    const { stdout, stderr } = await runProcess([file, ...args], { cwd, env, extendEnv: false }).pipe(Effect.catchTag('ProcessError', Effect.succeed), Effect.provide(layer), Effect.runPromise);
    const printed = `${stdout}${stderr}`;

    expect(printed.match(/said(?::[\w\-]+)+:/gv)?.toSorted()).toStrictEqual(said.toSorted());
});
