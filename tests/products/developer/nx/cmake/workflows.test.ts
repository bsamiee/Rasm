import { createDependencies, createNodes } from '@rasm/nx-cmake';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { buildFolders, cmake, commands, library, preset, presets, root, workflows } from '#/fixtures';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const host = { ...root('host'), ...library('host', 'find_package(Sdk REQUIRED)') };
const both = ['build/first/host', 'build/second/host'];
const second = ['build/second/host'];

// --- [MODELS] --------------------------------------------------------------------------

const Partial = Schema.Struct({
    errors: Schema.Tuple([Schema.Tuple([Schema.Literal('refused/CMakePresets.json'), Schema.Unknown])]),
    partialResults: Schema.Tuple([Schema.Tuple([Schema.Literal('held/CMakePresets.json'), Schema.Struct({ projects: Schema.Struct({ 'held/core': Schema.Struct({ name: Schema.Literal('core') }), 'held/tool': Schema.Struct({ name: Schema.Literal('tool') }) }) })])]),
}).annotate({ description: 'The error of a pass over two presets files, one refused and one inferred' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const disabling = (value: unknown) => ({ cacheVariables: { CMAKE_DISABLE_FIND_PACKAGE_Sdk: value } });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workflows serving a member', () => {
    it.for([
        { value: 'ON', folders: second },
        { value: 'on', folders: second },
        { value: '1', folders: second },
        { value: 'Y', folders: second },
        { value: 'YES', folders: second },
        { value: 'TRUE', folders: second },
        { value: true, folders: second },
        { value: { type: 'BOOL', value: 'ON' }, folders: second },
        { value: { type: 'BOOL', value: true }, folders: second },
        { value: 'OFF', folders: both },
        { value: '0', folders: both },
        { value: '2', folders: both },
        { value: '', folders: both },
        { value: 'Sdk-NOTFOUND', folders: both },
        { value: false, folders: both },
        { value: { type: 'BOOL', value: false }, folders: both },
        { value: null, folders: both },
    ])('build a member requiring Sdk in $folders where the first sets CMAKE_DISABLE_FIND_PACKAGE_Sdk to $value, as find_package reads that value', async ({ value, folders }, { workspace }) => {
        const graph = await workspace.write({ ...host, 'CMakePresets.json': presets([preset('first', disabling(value)), preset('second')]) }).graph(cmake);

        expect(buildFolders(graph, 'host')).toStrictEqual(folders);
    });

    it.for([
        { call: 'find_package(Sdk REQUIRED)', folders: second },
        { call: 'find_package(Sdk 9.1 CONFIG REQUIRED)', folders: second },
        { call: 'FIND_PACKAGE(Sdk REQUIRED)', folders: second },
        { call: 'find_package(\n    "Sdk"\n    REQUIRED # names the release\n)', folders: second },
        { call: 'find_package(Sdk)', folders: both },
        { call: 'find_package(Sdk QUIET)', folders: both },
        { call: 'find_package(Other REQUIRED)', folders: both },
        { call: '# find_package(Sdk REQUIRED)', folders: both },
        { call: '#[[ find_package(Sdk REQUIRED) ]]', folders: both },
    ])('build a member stating $call in $folders where the first disables Sdk', async ({ call, folders }, { workspace }) => {
        const graph = await workspace.write({ ...root('host'), ...library('host', call), 'CMakePresets.json': presets([preset('first', disabling(true)), preset('second')]) }).graph(cmake);

        expect(buildFolders(graph, 'host')).toStrictEqual(folders);
    });

    it('leave out one disabling a package a member requires through a chain of links', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...root('host', 'bridge', 'tool', 'plain'),
                ...library('host', 'find_package(Sdk REQUIRED)'),
                ...library('bridge', 'target_link_libraries(bridge PUBLIC host)'),
                ...library('tool', 'target_link_libraries(tool PRIVATE bridge)'),
                ...library('plain'),
                'CMakePresets.json': presets([preset('portable', disabling(true)), preset('hosted')]),
            })
            .graph(cmake);

        expect(Record.map(graph.nodes, ({ name }) => buildFolders(graph, name))).toStrictEqual({
            host: ['build/hosted/host'],
            bridge: ['build/hosted/bridge'],
            tool: ['build/hosted/tool'],
            plain: ['build/portable/plain', 'build/hosted/plain'],
        });
    });

    it('leave out one disabling a package a nested list file of the member requires, and keep it for a sibling', async ({ workspace }) => {
        const graph = await workspace.write({ ...root('outer', 'sibling'), ...library('outer', 'add_subdirectory(inner)'), 'outer/inner/CMakeLists.txt': 'find_package(Sdk REQUIRED)\n', ...library('sibling'), 'CMakePresets.json': presets([preset('portable', disabling(true)), preset('hosted')]) }).graph(cmake);

        expect([buildFolders(graph, 'outer'), buildFolders(graph, 'sibling')]).toStrictEqual([['build/hosted/outer'], ['build/portable/sibling', 'build/hosted/sibling']]);
    });

    it('make the first the default of the targets and name a configuration after each later one', async ({ workspace }) => {
        const graph = await workspace.write({ ...host, 'CMakePresets.json': presets([preset('portable', disabling(true)), preset('hosted'), preset('release'), preset('portable-release', disabling(true))]) }).graph(cmake);

        const { configurations = {} } = graph.nodes['host']?.data.targets?.['build--cmake'] ?? {};
        expect([Record.keys(configurations), buildFolders(graph, 'host')]).toStrictEqual([['release'], ['build/hosted/host', 'build/release/host']]);
    });

    it('refuse a presets file leaving a member none, naming the packages and the member', async ({ workspace }) => {
        const read = workspace.write({ ...root('host'), ...library('host', 'find_package(Sdk REQUIRED)', 'find_package(Kit REQUIRED)'), 'CMakePresets.json': presets([preset('portable', disabling(true))]) }).graph(cmake);

        await expect(read).rejects.toSatisfy(refused(/^CMakePresets\.json lists no workflow preset whose configure preset leaves Sdk and Kit enabled, which host requires$/u));
    });
});

describe('cache variables a configure preset inherits', () => {
    it.for([
        { case: 'states none of its own', child: {}, inherits: 'base', folders: second },
        { case: 'states its own value', child: disabling(false), inherits: 'base', folders: both },
        { case: 'states null', child: disabling(null), inherits: 'base', folders: both },
        { case: 'inherits an enabling preset before the disabling one', child: {}, inherits: ['enabling', 'base'], folders: both },
        { case: 'inherits the disabling preset before an enabling one', child: {}, inherits: ['base', 'enabling'], folders: second },
        { case: 'inherits the disabling preset through another', child: {}, inherits: 'middle', folders: second },
    ])('come from the nearest preset stating one, so a first preset that $case leaves a member requiring the disabled package $folders', async ({ child, inherits, folders }, { workspace }) => {
        const inheriting = [preset('first', { inherits, ...child }), preset('second'), { name: 'base', ...disabling(true) }, { name: 'enabling', ...disabling(false) }, { name: 'middle', inherits: 'base' }];

        const graph = await workspace.write({ ...host, 'CMakePresets.json': presets(inheriting, { workflowPresets: workflows('first', 'second') }) }).graph(cmake);

        expect(buildFolders(graph, 'host')).toStrictEqual(folders);
    });
});

describe('binary folders', () => {
    it.for([
        { binaryDir: `\${sourceDir}/out/\${presetName}`, cached: true },
        { binaryDir: 'out/first', cached: true },
        { binaryDir: `\${sourceDir}/../out`, cached: false },
        { binaryDir: '/opt/out', cached: false },
        { binaryDir: '$env{OUT}/first', cached: false },
        { binaryDir: `\${sourceDir}/out/$env{ENGINE}`, cached: false },
    ])('give the workflow of $binaryDir cached targets ($cached), as Nx stores no output outside the workspace or named through the environment, and install--cmake either way', async ({ binaryDir, cached }, { workspace }) => {
        const graph = await workspace.write({ ...root('core'), ...library('core'), 'CMakePresets.json': presets([preset('first', { binaryDir, cacheVariables: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy' } })]) }).graph(cmake);

        const { targets = {} } = graph.nodes['core']?.data ?? {};
        expect(Record.map({ build: 'build--cmake', check: 'check--clang-tidy', fix: 'fix--clang-tidy', install: 'install--cmake' }, (target) => target in targets)).toStrictEqual({ build: cached, check: cached, fix: cached, install: true });
    });

    it('leave every default to the first workflow whose folder the workspace holds, as a member builds, tests, and installs one tree unless a run names another', async ({ workspace }) => {
        const graph = await workspace.write({ ...root('core'), ...library('core'), 'CMakePresets.json': presets([preset('outside', { binaryDir: '/opt/out' }), preset('inside')]) }).graph(cmake);

        const { configurations = {} } = graph.nodes['core']?.data.targets?.['install--cmake'] ?? {};
        const [built] = await commands(graph, 'core', 'build--cmake');
        const [installed] = await commands(graph, 'core', 'install--cmake');
        expect([built, installed, Record.keys(configurations)]).toStrictEqual(['cmake --preset inside', 'cmake --preset inside', ['outside']]);
    });
});

describe('presets files cmake refuses', () => {
    it.for([
        { case: 'a configure preset inheriting one the file does not define', stated: presets([preset('default', { inherits: 'absent' })]), refusal: /^CMakePresets\.json lists configure preset default inheriting absent, a preset it does not define, which cmake refuses$/u },
        { case: 'a workflow opening with a build step', stated: presets([preset('default')], { workflowPresets: [{ name: 'default', steps: [{ type: 'build', name: 'default' }] }] }), refusal: /^CMakePresets\.json lists workflow preset default opening with no configure step, which cmake refuses$/u },
        { case: 'a workflow holding no step', stated: presets([preset('default')], { workflowPresets: [{ name: 'default', steps: [] }] }), refusal: /^CMakePresets\.json lists workflow preset default opening with no configure step, which cmake refuses$/u },
        { case: 'a workflow configuring through a preset the file does not define', stated: presets([preset('default')], { workflowPresets: workflows('absent') }), refusal: /^CMakePresets\.json lists workflow preset absent configuring through absent, a configure preset it does not define, which cmake refuses$/u },
    ])('fail the graph for $case, naming the file and the preset', async ({ stated, refusal }, { workspace }) => {
        const read = workspace.write({ ...root('core'), ...library('core'), 'CMakePresets.json': stated }).graph(cmake);

        await expect(read).rejects.toSatisfy(refused(refusal));
    });

    it('fail their own tree alone, every other tree keeping its projects and its link edges', async ({ workspace }) => {
        const placed = (folder: string, files: Readonly<Record<string, string>>) => Record.mapKeys(files, (file) => `${folder}/${file}`);
        workspace
            .write(placed('held', { ...root('core', 'tool'), ...library('core'), ...library('tool', 'target_link_libraries(tool PRIVATE core)'), 'CMakePresets.json': presets([preset('default')]) }))
            .write(placed('refused', { ...root('core'), ...library('core'), 'CMakePresets.json': presets([preset('default', { inherits: 'absent' })]) }));
        const context = { nxJsonConfiguration: {}, workspaceRoot: workspace.root };

        await expect(createNodes[1](['held/CMakePresets.json', 'refused/CMakePresets.json'], undefined, context)).rejects.toSatisfy(Schema.is(Partial));
        const edges = await createDependencies(undefined, {
            ...context,
            projects: { core: { name: 'core', root: 'held/core' }, tool: { name: 'tool', root: 'held/tool' } },
            externalNodes: {},
            fileMap: { nonProjectFiles: [], projectFileMap: {} },
            filesToProcess: { nonProjectFiles: [], projectFileMap: {} },
        });

        expect(edges).toStrictEqual([{ source: 'tool', target: 'core', type: 'static', sourceFile: 'held/tool/CMakeLists.txt' }]);
    });
});
