import { mkdirSync, symlinkSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { it, shimmed } from '@rasm/testing/nx';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { cmake, hash, library, preset, presets, rerun, root } from '#/fixtures';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const members = { ...root('host', 'tool', 'plain'), ...library('host', 'find_package(Sdk REQUIRED)'), ...library('tool', 'target_link_libraries(tool PRIVATE host)'), ...library('plain') };
const portable = { CMAKE_DISABLE_FIND_PACKAGE_Sdk: true };
const families = {
    ...members,
    'CMakePresets.json': presets([preset('llvm', { toolchainFile: 'toolchains/llvm.cmake', cacheVariables: portable }), preset('xcode', { toolchainFile: 'toolchains/xcode.cmake' })]),
    'toolchains/llvm.cmake': `include("\${CMAKE_CURRENT_LIST_DIR}/flags/llvm.cmake")\ninclude("\${CMAKE_CURRENT_LIST_DIR}/../shared/flags.cmake")\n`,
    'toolchains/flags/llvm.cmake': 'set(FIXTURE_LLVM ON)\n',
    'toolchains/xcode.cmake': `include("\${CMAKE_CURRENT_LIST_DIR}/../shared/flags.cmake")\n`,
    'shared/flags.cmake': 'set(FIXTURE_SHARED ON)\n',
    'cmake/options.cmake': 'set(FIXTURE_OPTIONS ON)\n',
};
const triplets = {
    'triplets/llvm.cmake': `list(APPEND VCPKG_HASH_ADDITIONAL_FILES "\${CMAKE_CURRENT_LIST_DIR}/../seeds/llvm.txt")\n`,
    'triplets/tools.cmake': 'set(VCPKG_CRT_LINKAGE dynamic)\n',
    'triplets/xcode.cmake': `set(VCPKG_HASH_ADDITIONAL_FILES "\${CMAKE_CURRENT_LIST_DIR}/../seeds/xcode.txt")\n`,
    'seeds/llvm.txt': 'llvm\n',
    'seeds/xcode.txt': 'xcode\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const vendored = (file: string) => presets([preset('default')], { vendor: { 'rasm.dev/nx-cmake': { inputs: { Sdk: [file] } } } });

const overlaid = (variables: Readonly<Record<string, string>> = {}) => presets([preset('llvm', { cacheVariables: { VCPKG_TARGET_TRIPLET: 'llvm', ...portable, ...variables } }), preset('xcode', { cacheVariables: { VCPKG_TARGET_TRIPLET: 'xcode', VCPKG_HOST_TRIPLET: 'tools', ...variables } })]);

const manifest = (stated: Readonly<Record<string, unknown>> = {}) => JSON.stringify({ name: 'fixture', dependencies: [], ...stated });

const compiling = (compiler: string) => `set(CMAKE_HOST_APPLE OFF)\nset(CMAKE_CXX_COMPILER "${compiler}")\n`;

const releases = (folder: string, names: readonly string[]) => {
    shimmed(
        folder,
        Record.fromIterableWith(names, (name) => [name, `/bin/cat '${join(folder, name)}.release'`]),
    );
    const release = (name: string, version: string) => writeFileSync(join(folder, `${name}.release`), `fixture ${name} ${version}\n`);
    names.forEach((name) => release(name, '1.0.0'));
    return release;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('vendor inputs', () => {
    it.for([
        { stated: `\${sourceDir}/sdk/version.h`, edited: 'sdk/version.h' },
        { stated: 'sdk/version.h', edited: 'sdk/version.h' },
    ])('stated as $stated rerun the members requiring their package, through a link too, and no other member', async ({ stated, edited }, { workspace }) => {
        workspace.write({ ...members, 'CMakePresets.json': vendored(stated), [edited]: '#define SDK 1\n' });

        const changed = await rerun(workspace, 'build--cmake', ['host', 'tool', 'plain'], () => workspace.write({ [edited]: '#define SDK 2\n' }));

        expect(changed).toStrictEqual(['host', 'tool']);
    });

    it('resolve against the folder of a nested presets file', async ({ workspace }) => {
        workspace.write({ ...Record.mapKeys(members, (file) => `nested/${file}`), 'nested/CMakePresets.json': vendored(`\${sourceDir}/sdk/version.h`), 'nested/sdk/version.h': '#define SDK 1\n', 'sdk/version.h': '#define SDK 1\n' });

        const elsewhere = await rerun(workspace, 'build--cmake', ['host'], () => workspace.write({ 'sdk/version.h': '#define SDK 2\n' }));
        const beside = await rerun(workspace, 'build--cmake', ['host'], () => workspace.write({ 'nested/sdk/version.h': '#define SDK 2\n' }));

        expect([elsewhere, beside]).toStrictEqual([[], ['host']]);
    });

    it('outside the workspace hash by their contents and not by the folder a variable names', async ({ workspace, scratch }) => {
        const [first, moved] = [scratch('sdk-'), scratch('sdk-')];
        [first, moved].forEach((folder) => writeFileSync(join(folder, 'version.h'), '#define SDK 1\n'));
        const graph = await workspace.write({ ...members, 'CMakePresets.json': vendored('$env{SDK_ROOT}/version.h') }).graph(cmake);
        const read = (folder: string) => hash(workspace, graph, 'host', 'build--cmake', { SDK_ROOT: folder });

        const [held, elsewhere] = [await read(first), await read(moved)];
        writeFileSync(join(first, 'version.h'), '#define SDK 2\n');

        expect([held === elsewhere, held === (await read(first))]).toStrictEqual([true, false]);
    });
});

describe('files a toolchain reads', () => {
    it.for([
        { edited: 'toolchains/llvm.cmake', projects: ['plain'] },
        { edited: 'toolchains/flags/llvm.cmake', projects: ['plain'] },
        { edited: 'toolchains/xcode.cmake', projects: ['host', 'tool', 'plain'] },
        { edited: 'shared/flags.cmake', projects: ['host', 'tool', 'plain'] },
        { edited: 'cmake/options.cmake', projects: ['host', 'tool', 'plain'] },
    ] as const)('rerun the members its workflow serves and no other, $projects on an edit of $edited', async ({ edited, projects }, { workspace }) => {
        workspace.write(families);

        const changed = await rerun(workspace, 'build--cmake', ['host', 'tool', 'plain'], () => workspace.write({ [edited]: `${families[edited]}set(FIXTURE_EDITED ON)\n` }));

        expect(changed).toStrictEqual(projects);
    });

    it.for([
        { edited: 'triplets/llvm.cmake', projects: ['plain'] },
        { edited: 'seeds/llvm.txt', projects: ['plain'] },
        { edited: 'triplets/xcode.cmake', projects: ['host', 'tool', 'plain'] },
        { edited: 'triplets/tools.cmake', projects: ['host', 'tool', 'plain'] },
        { edited: 'seeds/xcode.txt', projects: ['host', 'tool', 'plain'] },
    ] as const)('rerun the members served by the workflow whose target or host triplet reads them, $projects on an edit of $edited', async ({ edited, projects }, { workspace }) => {
        workspace.write({ ...members, ...triplets, 'CMakePresets.json': overlaid(), 'vcpkg.json': manifest({ 'vcpkg-configuration': { 'overlay-triplets': ['triplets'] } }) });

        const changed = await rerun(workspace, 'build--cmake', ['host', 'tool', 'plain'], () => workspace.write({ [edited]: `${triplets[edited]}# edited\n` }));

        expect(changed).toStrictEqual(projects);
    });

    it.for([
        { case: 'VCPKG_OVERLAY_TRIPLETS', variables: { VCPKG_OVERLAY_TRIPLETS: `\${sourceDir}/absent;\${sourceDir}/triplets` }, files: {}, projects: [] },
        { case: 'vcpkg-configuration.json', variables: {}, files: { 'vcpkg-configuration.json': JSON.stringify({ 'overlay-triplets': ['./triplets'] }) }, projects: [] },
        { case: 'the manifest VCPKG_MANIFEST_DIR names', variables: { VCPKG_MANIFEST_DIR: `\${sourceDir}/ports` }, files: { 'ports/vcpkg.json': manifest({ 'vcpkg-configuration': { 'overlay-triplets': ['../triplets'] } }) }, projects: [] },
        { case: 'a manifest no workflow reads', variables: {}, files: { 'ports/vcpkg.json': manifest({ 'vcpkg-configuration': { 'overlay-triplets': ['../triplets'] } }) }, projects: ['host'] },
    ])('find a triplet through the overlay folders of $case, so an edit to the triplet of another workflow reruns $projects', async ({ variables, files, projects }, { workspace }) => {
        workspace.write({ ...members, ...triplets, 'CMakePresets.json': overlaid(variables), ...files });

        const changed = await rerun(workspace, 'build--cmake', ['host'], () => workspace.write({ 'triplets/llvm.cmake': 'set(VCPKG_CRT_LINKAGE static)\n' }));

        expect(changed).toStrictEqual(projects);
    });
});

describe('compiler releases', () => {
    it.for([
        { deciding: 'chained', stated: { toolchainFile: 'given.cmake', cacheVariables: { VCPKG_CHAINLOAD_TOOLCHAIN_FILE: `\${sourceDir}/chained.cmake`, CMAKE_TOOLCHAIN_FILE: `\${sourceDir}/variable.cmake` } } },
        { deciding: 'given', stated: { toolchainFile: 'given.cmake', cacheVariables: { CMAKE_TOOLCHAIN_FILE: `\${sourceDir}/variable.cmake` } } },
        { deciding: 'variable', stated: { cacheVariables: { CMAKE_TOOLCHAIN_FILE: `\${sourceDir}/variable.cmake` } } },
    ])('rerun a member for the toolchain deciding its compiler alone, $deciding', async ({ deciding, stated }, { workspace, scratch }) => {
        const folder = scratch('compilers-');
        const release = releases(folder, ['chained', 'given', 'variable']);
        workspace.write({ ...root('core'), ...library('core'), 'CMakePresets.json': presets([preset('default', stated)]), 'chained.cmake': compiling(join(folder, 'chained')), 'given.cmake': compiling(join(folder, 'given')), 'variable.cmake': compiling(join(folder, 'variable')) });

        const chained = await rerun(workspace, 'build--cmake', ['core'], () => release('chained', '2.0.0'));
        const given = await rerun(workspace, 'build--cmake', ['core'], () => release('given', '2.0.0'));
        const variable = await rerun(workspace, 'build--cmake', ['core'], () => release('variable', '2.0.0'));

        expect({ chained, given, variable }).toStrictEqual({ chained: [], given: [], variable: [], [deciding]: ['core'] });
    });

    it.for([
        { case: 'another cached workflow', second: {}, reruns: ['core'] },
        { case: 'a workflow building outside the workspace', second: { binaryDir: '$env{OUT}/second' }, reruns: [] },
    ])('of $case rerun $reruns', async ({ second, reruns }, { workspace, scratch }) => {
        const folder = scratch('compilers-');
        const release = releases(folder, ['first', 'second']);
        workspace.write({
            ...root('core'),
            ...library('core'),
            'CMakePresets.json': presets([preset('first', { toolchainFile: 'first.cmake' }), preset('second', { toolchainFile: 'second.cmake', ...second })]),
            'first.cmake': compiling(join(folder, 'first')),
            'second.cmake': compiling(join(folder, 'second')),
        });

        const changed = await rerun(workspace, 'build--cmake', ['core'], () => release('second', '2.0.0'));

        expect(changed).toStrictEqual(reruns);
    });
});

describe('clang-tidy', () => {
    it.for([
        { target: 'check--clang-tidy', projects: ['core'] },
        { target: 'build--cmake', projects: [] },
    ])('reruns $projects in $target on its own release', async ({ target, projects }, { workspace, scratch }) => {
        const release = releases(scratch('tools-'), ['clang-tidy']);
        workspace.write({ ...root('core'), ...library('core'), 'CMakePresets.json': presets([preset('default', { cacheVariables: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy' } })]) });

        const changed = await rerun(workspace, target, ['core'], () => release('clang-tidy', '2.0.0'));

        expect(changed).toStrictEqual(projects);
    });

    it('hashes a config file outside the workspace by its contents and not by the folder a variable names', async ({ workspace, scratch }) => {
        const [first, moved] = [scratch('config-'), scratch('config-')];
        [first, moved].forEach((folder) => writeFileSync(join(folder, 'tidy.yaml'), "Checks: '-*,modernize-*'\n"));
        const graph = await workspace.write({ ...root('core'), ...library('core'), 'CMakePresets.json': presets([preset('default', { cacheVariables: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy;--config-file=$env{TIDY_ROOT}/tidy.yaml' } })]) }).graph(cmake);
        const read = (folder: string) => hash(workspace, graph, 'core', 'check--clang-tidy', { TIDY_ROOT: folder });

        const [held, elsewhere] = [await read(first), await read(moved)];
        writeFileSync(join(first, 'tidy.yaml'), "Checks: '-*,bugprone-*'\n");

        expect([held === elsewhere, held === (await read(first))]).toStrictEqual([true, false]);
    });
});

describe('plugin package', () => {
    it('reruns every member of a workspace that holds it on an edit to its sources', async ({ workspace }) => {
        workspace.write({
            'package.json': '{ "name": "repo", "private": true, "workspaces": ["plugins/*"] }\n',
            'plugins/cmake/package.json': '{ "name": "@rasm/nx-cmake", "version": "0.0.0" }\n',
            'plugins/cmake/plugin.ts': 'export {};\n',
            ...root('core'),
            ...library('core'),
            'CMakePresets.json': presets([preset('default')]),
        });
        const linked = join(workspace.root, 'node_modules/@rasm/nx-cmake');
        mkdirSync(dirname(linked), { recursive: true });
        symlinkSync('../../plugins/cmake', linked, 'dir');

        const changed = await rerun(workspace, 'build--cmake', ['core'], () => workspace.write({ 'plugins/cmake/plugin.ts': 'export const edited = true;\n' }));

        expect(changed).toStrictEqual(['core']);
    });
});
