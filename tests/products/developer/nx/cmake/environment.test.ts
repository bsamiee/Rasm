import { spawnSync } from 'node:child_process';
import { appendFileSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { it, shimmed, type Workspace } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';
import { cmake, preset, presets, root } from '#/fixtures';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPT = fileURLToPath(new URL('environment.cmake', import.meta.resolve('@rasm/nx-cmake/package.json')));
const IDENTITY = ['sh', '-c', 'echo "$CMAKE_SYSTEM_ENVIRONMENT_ACTION $CMAKE_SYSTEM_ENVIRONMENT_ID"'];
const ARGUMENTS = ['sh', '-c', `printf '%s\\n' "$@"`, 'sh'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = (workspace: Workspace, argv: readonly string[], ...defines: readonly string[]) => {
    const { status, stdout } = spawnSync(...workspace.spawned('cmake', [...defines, '-P', SCRIPT, '--', ...argv], { encoding: 'utf-8' }));
    return { status, stdout };
};

const naming = (workspace: Workspace, folder: string, release: string) => {
    const at = join(workspace.root, folder);
    shimmed(at, { 'clang++': `echo 'fixture clang version ${release}'` });
    workspace.write({ 'toolchain.cmake': `set(CMAKE_HOST_APPLE OFF)\nset(CMAKE_CXX_COMPILER "${join(at, 'clang++')}")\n` });
};

const tool = (value: string) => ({ ...root('tool'), 'tool/CMakeLists.txt': 'project(tool LANGUAGES CXX)\nadd_executable(tool tool.cpp)\n', 'tool/tool.cpp': `int main() { return ${value}; }\n` });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('environment.cmake', () => {
    it.for([
        { case: 'nothing', edit: () => undefined, equal: true },
        { case: 'a file READS leaves out', edit: (workspace: Workspace) => workspace.write({ 'other.cmake': 'set(OTHER OFF)\n' }), equal: true },
        { case: 'the first file READS lists', edit: (workspace: Workspace) => workspace.write({ 'CMakePresets.json': '{ "version": 11 }\n' }), equal: false },
        { case: 'a later file READS lists', edit: (workspace: Workspace) => workspace.write({ 'flags.cmake': 'set(FLAGS OFF)\n' }), equal: false },
        { case: 'the release of a compiler', edit: (workspace: Workspace) => naming(workspace, 'held', '23.1.1'), equal: false },
        { case: 'the path of a compiler', edit: (workspace: Workspace) => naming(workspace, 'moved', '23.1.0'), equal: false },
    ])('runs its command under one identity for one environment, kept ($equal) once $case changes', ({ edit, equal }, { workspace }) => {
        naming(workspace, 'held', '23.1.0');
        workspace.write({ 'CMakePresets.json': '{ "version": 10 }\n', 'flags.cmake': 'set(FLAGS ON)\n', 'other.cmake': 'set(OTHER ON)\n' });
        const read = () => run(workspace, IDENTITY, '-DTOOLCHAIN=toolchain.cmake', '-DREADS=CMakePresets.json;flags.cmake');
        const before = read();

        edit(workspace);
        const after = read();

        expect([before.status, /^REFRESH [0-9a-f]{64}\n$/u.test(before.stdout), after.stdout === before.stdout]).toStrictEqual([0, true, equal]);
    });

    it('runs its command under an identity of its files alone where no toolchain is named', ({ workspace }) => {
        workspace.write({ 'CMakePresets.json': '{ "version": 10 }\n' });

        const { status, stdout } = run(workspace, IDENTITY, '-DREADS=CMakePresets.json');

        expect([status, /^REFRESH [0-9a-f]{64}\n$/u.test(stdout)]).toStrictEqual([0, true]);
    });

    it.for([{ argument: 'two words' }, { argument: 'one;two' }, { argument: 'x=$HOME' }, { argument: `\${CMAKE_VERSION}` }, { argument: '"quoted"' }, { argument: '--' }, { argument: '-DNAME=value' }, { argument: '[a-z]' }, { argument: 'C:\\folder' }])(
        'hands its command the argument $argument whole, between its neighbors',
        ({ argument }, { workspace }) => {
            const { status, stdout } = run(workspace, [...ARGUMENTS, 'first', argument, 'last']);

            expect([status, stdout]).toStrictEqual([0, `first\n${argument}\nlast\n`]);
        },
    );

    it('fails with its command', ({ workspace }) => {
        expect(run(workspace, ['sh', '-c', 'exit 3']).status).toBe(1);
    });

    it('fails on a file READS lists and the workspace lacks, running no command', ({ workspace }) => {
        expect(run(workspace, ['sh', '-c', 'echo ran'], '-DREADS=absent.cmake')).toStrictEqual({ status: 1, stdout: '' });
    });

    it('refreshes the tree of a target once its toolchain changes a flag only the first configure of a tree reads', async ({ workspace }) => {
        const flagged = (value: number) => ({ 'toolchain.cmake': `set(CMAKE_CXX_FLAGS_INIT "-DFIXTURE_VALUE=${value}")\n` });
        const graph = await workspace.write({ ...tool('FIXTURE_VALUE'), ...flagged(11), 'CMakePresets.json': presets([preset('default', { toolchainFile: `\${sourceDir}/toolchain.cmake` })]) }).graph(cmake);
        const build = async () => {
            const { success } = await workspace.run(graph, 'tool', 'build--cmake');
            return [success, spawnSync(...workspace.spawned(join(workspace.root, 'build/default/tool/tool'), [])).status];
        };
        const first = await build();

        workspace.write(flagged(12));

        expect([first, await build()]).toStrictEqual([
            [true, 11],
            [true, 12],
        ]);
    });

    it('keeps the cache of a tree whose environment holds', async ({ workspace }) => {
        const graph = await workspace.write({ ...tool('0'), 'CMakePresets.json': presets([preset('default')]) }).graph(cmake);
        const cache = join(workspace.root, 'build/default/CMakeCache.txt');
        const first = await workspace.run(graph, 'tool', 'build--cmake');
        appendFileSync(cache, '\nKEPT:STRING=held\n');

        const { success } = await workspace.run(graph, 'tool', 'build--cmake');

        expect([first.success, success, /^KEPT:STRING=held$/mu.test(readFileSync(cache, 'utf-8'))]).toStrictEqual([true, true, true]);
    });
});
