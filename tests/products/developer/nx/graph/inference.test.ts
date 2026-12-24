import { execFile } from 'node:child_process';
import { copyFileSync, readFileSync } from 'node:fs';
import { delimiter, dirname, join } from 'node:path';
import process, { execPath } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { promisify } from 'node:util';
import { readJsonFile, workspaceRoot } from '@nx/devkit';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Duration, Formatter, Option, Predicate, Record, Schema } from 'effect';
import { expect } from 'vitest';
import { InferenceReport } from '#/inference-report';

// --- [TYPES] ---------------------------------------------------------------------------

interface Fixture {
    readonly options?: object;
    readonly files: Readonly<Record<string, string>>;
    readonly packages?: readonly string[];
    readonly tools?: Readonly<Record<string, string>>;
    readonly variables?: Readonly<Record<string, string>>;
}

const decodePlugins = Schema.decodeUnknownSync(Schema.Struct({ plugins: Schema.Array(Schema.Union([Schema.String, Schema.Struct({ plugin: Schema.String })])) }));
const decodeReport = Schema.decodeSync(Schema.fromJsonString(InferenceReport));

// --- [FIXTURES] ------------------------------------------------------------------------

const CHECKOUT = workspaceRoot;
const manifestOf = (name: string) => Option.getOrThrow(Option.fromUndefinedOr(NxWorkspace.findManifest(name, join(CHECKOUT, 'package.json'))));
const PLUGINS = decodePlugins(readJsonFile(join(CHECKOUT, 'nx.json'))).plugins.map((entry) => (Predicate.isString(entry) ? entry : entry.plugin));

const DOTNET_NODE = {
    projectType: 'library',
    language: 'C#',
    platform: 'AnyCPU',
    targetExt: '.dll',
    artifacts: '.artifacts/dotnet',
    evaluated: { configuration: 'Debug', outputs: [], published: [], documents: [], packed: '' },
    ...Record.fromIterableWith(['test', 'packable', 'publishable', 'portable'], (name) => [name, false] as const),
    ...Record.fromIterableWith(['testHost', 'benchHost', 'version', 'releases'], (name) => [name, null] as const),
    ...Record.fromIterableWith(['testResults', 'artifactsName'], (name) => [name, ''] as const),
    ...Record.fromIterableWith(['benchmarks', 'declared', 'references', 'inputs', 'imports', 'testInputs', 'supplied', 'assemblies', 'bases', 'packages', 'locks', 'restored', 'platforms', 'implicit', 'nativeAssets', 'nativeRuntimes', 'testPackages', 'environment', 'runtime', 'externalPaths', 'checks'], (name) => [name, []] as const),
};
const DOTNET_REPORT = Formatter.formatJson({ nodes: [{ ...DOTNET_NODE, file: 'apps/App/App.csproj', name: 'App', inputs: ['@headers@'] }], solutions: {}, failures: [], probed: [], variables: [] });
const [DOTNET_BEFORE = '', DOTNET_AFTER = ''] = DOTNET_REPORT.split('"@headers@"');

const FIXTURES: Readonly<Record<string, Fixture>> = {
    '@rasm/nx-dotnet': {
        files: { 'apps/App/App.csproj': '<Project Sdk="Microsoft.NET.Sdk" />\n', 'apps/App/App.cs': 'class App;\n', 'native/one.h': 'int one();\n', 'native/one.c': 'int one() { return 1; }\n' },
        tools: { dotnet: `case "$1" in --version) echo 10.0.100; exit ;; esac\ncd "$2" || exit\nprintf '%s' '${DOTNET_BEFORE}'\nfind native -name '*.h' | sort | sed 's/.*/"&"/' | paste -sd, - | tr -d '\\n'\nprintf '%s' '${DOTNET_AFTER}'` },
    },
    '@rasm/nx-unreal': {
        files: {
            'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n',
            'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Plugins": [{ "Name": "Marker", "Enabled": true }] }\n',
            'Game/Plugins/Marker/Marker.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.2.3", "nx": { "packages": { "Source/ThirdParty/Native": { "root": "libs/native" } } } }\n',
            'libs/CMakePresets.json': '{ "version": 10, "configurePresets": [{ "name": "unreal", "toolchainFile": "${sourceDir}/$env{TOOLCHAINS_FOLDER}/unreal.cmake" }] }\n',
            'libs/toolchains/unreal.cmake': 'set(CMAKE_CXX_STANDARD 20)\n',
            'libs/native/project.json': '{ "name": "native_lib" }\n',
            'libs/native/CMakeLists.txt': 'project(native LANGUAGES CXX)\n',
        },
        variables: { TOOLCHAINS_FOLDER: 'toolchains' },
    },
};

const it = Workspace.it.extend('traced', ({ workspace, scratch }) => async (name: string, { options = {}, files, packages = [], tools = {}, variables = {} }: Fixture) => {
    const folder = scratch('inference-');
    const home = join(folder, 'home');
    workspace
        .install(...[name, NxWorkspace.library.name, ...packages].map((held) => pathToFileURL(manifestOf(held)).href))
        .write({ '.gitignore': '.cache\nnode_modules\n', 'nx.json': Formatter.formatJson({ plugins: [{ plugin: name, options }] }), 'package.json': '{ "name": "repository", "private": true }', 'package-lock.json': '{ "name": "repository", "lockfileVersion": 3, "requires": true, "packages": { "": { "name": "repository" } } }', ...files })
        .commands(tools, { folder: join(folder, 'bin') });
    const [file, args, { env, ...placed }] = workspace.spawned(execPath, ['--disable-warning=ExperimentalWarning', `--import=${import.meta.resolve('#/trace')}`, fileURLToPath(import.meta.resolve('#/inference')), folder]);
    const isolated = Record.filter(env ?? {}, (value, variable) => variable === 'PATH' || process.env[variable] !== value);
    await promisify(execFile)(file, args, {
        ...placed,
        encoding: 'utf-8',
        maxBuffer: 2 ** 28,
        env: { ...isolated, HOME: home, ...variables, NX_ISOLATE_PLUGINS: 'false', NX_NATIVE_FILE_CACHE_DIRECTORY: join(folder, 'native'), GRAPH_TRACE: join(folder, 'trace.jsonl'), GRAPH_PLUGINS: [join(CHECKOUT, 'products/developer/nx'), dirname(manifestOf(NxWorkspace.library.name))].join(delimiter), GRAPH_NX: dirname(manifestOf('nx')) },
    });
    return decodeReport((process.env['INFERENCE_KEEP'] === undefined ? undefined : copyFileSync(join(folder, 'report.json'), join(process.env['INFERENCE_KEEP'], name.replaceAll('/', '_') + '.json')), readFileSync(join(folder, 'report.json'), 'utf-8')));
});

// --- [TESTS] ---------------------------------------------------------------------------

it.concurrent.for(PLUGINS)('%s infers after any change what it infers without a cache', { timeout: Duration.toMillis('5 minutes') }, async (plugin, { traced }) => {
    const report = await traced(plugin, Option.getOrThrow(Record.get(FIXTURES, plugin)));

    expect(report.refused).toStrictEqual([]);
    expect(report.rows.filter(({ stale }) => stale.length > 0)).toStrictEqual([]);
});
