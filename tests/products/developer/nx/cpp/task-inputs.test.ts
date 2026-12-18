import { arch } from 'node:os';
import cpp from '@rasm/nx-cpp';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/configured-tree';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\n';
const CORE = { 'CMakeLists.txt': `${ROOT}add_subdirectory(libs/core)\n`, 'libs/core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\n', 'libs/core/core.cpp': 'int one() { return 1; }\n' };
const CHECKS = 'Checks: "-*,modernize-use-nullptr"\n';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test.extend('hashed', ({ workspace }) =>
    async (project: string, target: string, files: Readonly<Record<string, string>>) =>
        workspace.hashed({ graph: await workspace.write(files).graph(cpp), project, target }));

describe('build', () => {
    it.for([
        {
            case: 'a module and a header outside its CMake tree',
            folder: 'nested',
            presets: { default: {} },
            files: {
                'CMakeLists.txt': `${ROOT}add_subdirectory(core)\nadd_subdirectory(sibling)\n`,
                'core/CMakeLists.txt': 'include("../../shared/settings.cmake")\nproject(core LANGUAGES CXX)\nadd_executable(core main.cpp)\ntarget_include_directories(core PRIVATE "../../shared/include")\n',
                'core/main.cpp': '#include "settings.h"\n\nint main() { return RESULT; }\n',
                'sibling/CMakeLists.txt': 'project(sibling LANGUAGES CXX)\nadd_library(sibling STATIC sibling.cpp)\n',
                'sibling/sibling.cpp': 'int sibling() { return 0; }\n',
                '../shared/settings.cmake': 'set(CMAKE_CXX_STANDARD 20)\n',
                '../shared/include/settings.h': '#define RESULT 0\n',
            },
            read: { 'shared/settings.cmake': 'set(CMAKE_CXX_STANDARD 23)\n', 'shared/include/settings.h': '#define RESULT 1\n' },
            unread: { 'shared/include/README.md': '# settings\n', 'nested/sibling/CMakeLists.txt': 'project(sibling LANGUAGES CXX)\nadd_library(sibling STATIC sibling.cpp)\ntarget_compile_definitions(sibling PRIVATE SIBLING)\n' },
        },
        {
            case: 'the header of an interface library no project of its own builds',
            folder: '.',
            presets: { default: {} },
            files: {
                ...CORE,
                'CMakeLists.txt': `${ROOT}add_subdirectory(headers)\nadd_subdirectory(libs/core)\n`,
                'libs/core/CMakeLists.txt': `${CORE['libs/core/CMakeLists.txt']}target_link_libraries(core PRIVATE headers)\n`,
                'headers/CMakeLists.txt': 'add_library(headers INTERFACE)\ntarget_sources(headers INTERFACE FILE_SET HEADERS BASE_DIRS ${CMAKE_CURRENT_SOURCE_DIR} FILES one.hpp)\n',
                'headers/one.hpp': 'int one();\n',
            },
            read: { 'headers/one.hpp': 'int one() noexcept;\n' },
            unread: { 'headers/README.md': '# headers\n' },
        },
        {
            case: 'the module of the one preset that gives it something to build',
            folder: '.',
            presets: { headers: {}, sources: { SOURCES: true } },
            files: {
                ...CORE,
                'CMakeLists.txt': `${ROOT}if(SOURCES)\n    include(cmake/sources.cmake)\nelse()\n    include(cmake/headers.cmake)\nendif()\nadd_subdirectory(libs/core)\n`,
                'cmake/sources.cmake': 'set(KIND sources)\n',
                'cmake/headers.cmake': 'set(KIND headers)\n',
                'libs/core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(headers INTERFACE)\nif(SOURCES)\n    add_library(core STATIC core.cpp)\nendif()\n',
            },
            read: { 'cmake/sources.cmake': 'set(KIND compiled)\n' },
            unread: { 'cmake/headers.cmake': 'set(KIND interface)\n' },
        },
    ])('hashes $case', async ({ folder, presets, files, read, unread }, { configured, hashed, workspace }) => {
        workspace.write({ '.gitignore': '.cache/\nbuild/\n', 'nx.json': Formatter.formatJson({ namedInputs: { default: ['{projectRoot}/**/*', '!{projectRoot}/**/*.md'] } }) });
        await configured(files, { folder, presets });
        const before = await hashed('core', 'build', {});
        const graph = await workspace.write(unread).graph(cpp);
        const build = { graph, project: 'core', target: 'build' };
        const ignored = await workspace.hashed(build);
        const ignoredInputs = await workspace.planned(build);

        const edited = await globalThis.Array.fromAsync(Record.toEntries<string, string>(read), ([file, text]) => hashed('core', 'build', { [file]: text }));

        expect(ignored, Formatter.formatJson({ files: ignoredInputs.files, configured: graph.nodes['core']?.data.targets?.['build']?.inputs })).toBe(before);
        expect(new Set([before, ...edited]).size).toBe(edited.length + 1);
    });

    it('hashes the overlay triplet a vcpkg port installs under, and no triplet beside it', async ({ configured, hashed }) => {
        vi.stubEnv('VCPKG_BINARY_SOURCES', 'clear');
        vi.stubEnv('VCPKG_DISABLE_METRICS', '1');
        vi.stubEnv('VCPKG_OVERLAY_PORTS', undefined);
        const triplet = (linkage: string) => `set(VCPKG_TARGET_ARCHITECTURE ${arch()})\nset(VCPKG_CRT_LINKAGE dynamic)\nset(VCPKG_LIBRARY_LINKAGE ${linkage})\nif(NOT CMAKE_HOST_WIN32)\n    set(VCPKG_CMAKE_SYSTEM_NAME "\${CMAKE_HOST_SYSTEM_NAME}")\nendif()\n`;
        await configured(
            {
                'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES NONE)\n',
                'vcpkg.json': Formatter.formatJson({ name: 'kit', dependencies: ['one-port'], configuration: { 'overlay-ports': ['ports'], 'overlay-triplets': ['triplets'] } }),
                'ports/one-port/vcpkg.json': '{ "name": "one-port", "version": "1.0.0" }',
                'ports/one-port/portfile.cmake': 'set(VCPKG_POLICY_EMPTY_INCLUDE_FOLDER enabled)\nfile(WRITE "${CURRENT_PACKAGES_DIR}/share/${PORT}/copyright" "public domain\\n")\n',
                'triplets/selected.cmake': triplet('static'),
                'triplets/other.cmake': triplet('static'),
            },
            {
                stated: {
                    configurePresets: [
                        {
                            name: 'default',
                            generator: 'Ninja',
                            binaryDir: '${sourceDir}/build/${presetName}',
                            toolchainFile: '$env{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake',
                            cacheVariables: { VCPKG_TARGET_TRIPLET: 'selected', VCPKG_HOST_TRIPLET: 'selected', VCPKG_INSTALL_OPTIONS: '--x-buildtrees-root=${sourceDir}/build/vcpkg/trees;--x-packages-root=${sourceDir}/build/vcpkg/packages' },
                        },
                    ],
                },
            },
        );
        const before = await hashed('one-port', 'build', {});

        const ignored = await hashed('one-port', 'build', { 'triplets/other.cmake': triplet('dynamic') });
        const edited = await hashed('one-port', 'build', { 'triplets/selected.cmake': triplet('dynamic') });

        expect([ignored === before, edited === before]).toStrictEqual([true, false]);
    });
});

describe('check', () => {
    it.for([
        { case: 'the file --config-file names through ${sourceDir}', launcher: 'clang-tidy;--config-file=${sourceDir}/tools/tidy.yaml', read: ['tools/tidy.yaml'], unread: ['.clang-tidy', 'libs/core/.clang-tidy'] },
        { case: 'the file a relative --config-file names from the build folder', launcher: 'clang-tidy;--config-file=../../tools/tidy.yaml', read: ['tools/tidy.yaml'], unread: ['.clang-tidy', 'libs/core/.clang-tidy'] },
        { case: 'each .clang-tidy above and inside its folder', launcher: 'clang-tidy', read: ['.clang-tidy', 'libs/.clang-tidy', 'libs/core/.clang-tidy', 'libs/core/detail/.clang-tidy'], unread: ['libs/other/.clang-tidy', 'tools/tidy.yaml'] },
    ])('hashes $case', async ({ launcher, read, unread }, { configured, hashed, workspace }) => {
        await configured(CORE, { presets: { default: { CMAKE_CXX_CLANG_TIDY: launcher } } });
        const before = await hashed('core', 'check', {});
        const graph = await workspace.write(Record.fromIterableWith(unread, (file) => [file, CHECKS])).graph(cpp);
        const check = { graph, project: 'core', target: 'check' };
        const ignored = await workspace.hashed(check);
        const ignoredInputs = await workspace.planned(check);

        const edited = await globalThis.Array.fromAsync(read, (file) => hashed('core', 'check', { [file]: CHECKS }));

        expect(ignored, Formatter.formatJson({ files: ignoredInputs.files, configured: graph.nodes['core']?.data.targets?.['check']?.inputs })).toBe(before);
        expect(new Set([before, ...edited]).size).toBe(read.length + 1);
    });
});
