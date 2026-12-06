import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempDisposableSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import cpp from '@rasm/nx-cpp';
import { execute } from '@rasm/nx-cpp/executors/cmake';
import type { Workspace } from '@rasm/testing/nx';
import { Option, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROBED_KEYS = new Set(['CMAKE_MAKE_PROGRAM', 'CMAKE_CXX_COMPILER', 'CMAKE_C_COMPILER', 'CMAKE_OSX_SYSROOT', 'CMAKE_AR', 'CMAKE_RANLIB', 'CMAKE_LINKER']);

const tree = {
    'CMakeLists.txt': `cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nenable_testing()\ninclude(cmake/helpers.cmake)\nforeach(member IN ITEMS core tool)\n    add_subdirectory(libs/\${member})\nendforeach()\noption(FIXTURE_EXAMPLES "" OFF)\nif(FIXTURE_EXAMPLES)\n    add_subdirectory(examples)\nendif()\n`,
    'cmake/helpers.cmake': `function(fixture_library name)\n    add_library(\${name} STATIC \${ARGN})\nendfunction()\n`,
    'libs/core/CMakeLists.txt': `set(named fixture_core)\nproject(\${named} LANGUAGES CXX)\nfixture_library(\${PROJECT_NAME} core.cpp)\nadd_executable(fixture_core_test test.cpp)\ntarget_link_libraries(fixture_core_test PRIVATE fixture_core)\nadd_test(NAME fixture_core_test COMMAND fixture_core_test)\n`,
    'libs/core/core.cpp': 'int one() { return 1; }\n',
    'libs/core/test.cpp': 'int one();\n\nint main() { return one() == 1 ? 0 : 1; }\n',
    'libs/tool/CMakeLists.txt': `project(fixture_tool VERSION 0.1.0 LANGUAGES CXX)\nset(linked fixture_core)\nadd_executable(fixture_tool main.cpp)\ntarget_link_libraries(fixture_tool PRIVATE \${linked})\ninstall(TARGETS fixture_tool)\n`,
    'libs/tool/main.cpp': 'int one();\n\nint main() { return one() == 1 ? 0 : 1; }\n',
    'examples/CMakeLists.txt': 'project(fixture_examples LANGUAGES CXX)\nadd_executable(fixture_example main.cpp)\n',
    'examples/main.cpp': 'int main() { return 0; }\n',
};

// --- [SERVICES] ------------------------------------------------------------------------

const toolchainCache: { value: Readonly<Record<string, string>> | undefined } = { value: undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const readCompilerIds = (cmakeFilesDir: string): readonly (readonly [string, string])[] =>
    readdirSync(cmakeFilesDir, { withFileTypes: true })
        .filter((entry) => entry.isDirectory())
        .flatMap((entry) =>
            (['C', 'CXX'] as const).flatMap((lang) => {
                const file = join(cmakeFilesDir, entry.name, `CMake${lang}Compiler.cmake`);
                const match = existsSync(file) ? new RegExp(`set\\(CMAKE_${lang}_COMPILER_ID "([^"]+)"\\)`, 'u').exec(readFileSync(file, 'utf-8')) : null;
                return match?.[1] === undefined ? [] : ([[`CMAKE_${lang}_COMPILER_ID`, match[1]]] as const);
            }),
        );

const hostToolchain = (): Readonly<Record<string, string>> => {
    if (toolchainCache.value !== undefined) {
        return toolchainCache.value;
    }
    using probe = mkdtempDisposableSync(join(tmpdir(), 'nx-cpp-probe-'));
    writeFileSync(join(probe.path, 'CMakeLists.txt'), 'cmake_minimum_required(VERSION 4.5)\nproject(Probe LANGUAGES C CXX)\n');
    const buildDir = join(probe.path, 'build');
    execFileSync('cmake', ['-S', probe.path, '-B', buildDir, '-G', 'Ninja'], { stdio: 'ignore' });
    const cacheEntries = readFileSync(join(buildDir, 'CMakeCache.txt'), 'utf-8')
        .split(/\r?\n/u)
        .flatMap((line) => {
            const match = /^(?<name>[^#/\s:=]+):[^=]+=(?<value>.+)$/u.exec(line);
            const [name, value] = [match?.groups?.['name'], match?.groups?.['value']];
            return name !== undefined && value !== undefined && PROBED_KEYS.has(name) ? ([[name, value]] as const) : [];
        });
    const ids = readCompilerIds(join(buildDir, 'CMakeFiles'));
    const skipped = (['C', 'CXX'] as const).flatMap((lang) =>
        Option.isSome(Option.fromUndefinedOr(ids.find(([key]) => key === `CMAKE_${lang}_COMPILER_ID`)))
            ? ([
                  [`CMAKE_${lang}_COMPILER_WORKS`, '1'],
                  [`CMAKE_${lang}_COMPILER_ID_RUN`, '1'],
                  [`CMAKE_${lang}_ABI_COMPILED`, '1'],
              ] as const)
            : [],
    );
    toolchainCache.value = Record.fromEntries([...cacheEntries, ...ids, ...skipped]);
    return toolchainCache.value;
};

const presets = (configurations: Readonly<Record<string, Readonly<Record<string, unknown>>>>, extra: Readonly<Record<string, unknown>> = {}, fast = true) => {
    const base = fast ? hostToolchain() : {};
    return JSON.stringify({
        version: 10,
        configurePresets: Record.collect(configurations, (name, cacheVariables) => ({ name, generator: 'Ninja', binaryDir: `\${sourceDir}/build/\${presetName}`, cacheVariables: { ...base, ...cacheVariables } })),
        buildPresets: Record.keys(configurations).map((name) => ({ name, configurePreset: name })),
        testPresets: Record.keys(configurations).map((name) => ({ name, configurePreset: name })),
        workflowPresets: Record.keys(configurations).map((name) => ({ name, steps: ['configure', 'build', 'test'].map((type) => ({ type, name })) })),
        ...extra,
    });
};

const ran = (workspace: Workspace, graph: ProjectGraph, project: string, target: string, configuration?: string) => workspace.execute(execute, graph, project, target, configuration);

const configureTrees = (workspace: Workspace, graph: ProjectGraph, target = 'configure') => Promise.all(Record.keys(Record.filter(graph.nodes, ({ data }) => data.targets?.[target] !== undefined)).map((project) => workspace.execute(execute, graph, project, target)));

const configuredGraph = (workspace: Workspace, options?: Readonly<Record<string, unknown>>, configureTarget = 'configure') =>
    workspace
        .graph(cpp, options)
        .then((graph) => configureTrees(workspace, graph, configureTarget))
        .then(() => workspace.graph(cpp, options));

// --- [EXPORTS] -------------------------------------------------------------------------

export { configuredGraph, configureTrees, hostToolchain, presets, ran, tree };
