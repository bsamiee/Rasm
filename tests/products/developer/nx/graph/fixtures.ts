import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import { workspaceRoot } from '@nx/devkit';
import { Formatter, Option, Record, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const TYPED = { 'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }] }\n', 'tsconfig.node.json': '{ "extends": "./tsconfig.base.json", "include": ["libs"] }\n', 'tsconfig.base.json': '{ "compilerOptions": { "composite": true, "module": "preserve" } }\n' };
const REPOSITORY = { 'package.json': '{ "name": "repository", "private": true, "type": "module", "workspaces": ["apps/*", "libs/*"] }\n' };

const [BEFORE_HEADERS = '', AFTER_HEADERS = ''] = Formatter.formatJson({
    nodes: [
        {
            file: 'apps/App/App.csproj',
            name: 'App',
            projectType: 'library',
            language: 'C#',
            platform: 'AnyCPU',
            targetExt: '.dll',
            artifacts: '.artifacts/dotnet',
            evaluated: { configuration: 'Debug', outputs: [], documents: [], packed: '', platforms: [] },
            ...Struct.Record(['test', 'packable', 'publishable', 'portable'], false),
            ...Struct.Record(['testHost', 'benchHost', 'version', 'releases'], null),
            ...Struct.Record(['testResults', 'assets', 'artifactsName'], ''),
            ...Struct.Record(
                [
                    'benchmarks',
                    'declared',
                    'references',
                    'imports',
                    'testInputs',
                    'supplied',
                    'assemblies',
                    'bases',
                    'packages',
                    'locks',
                    'restored',
                    'platforms',
                    'implicit',
                    'nativeAssets',
                    'nativeContent',
                    'boundLibraries',
                    'nativeRuntimes',
                    'testPackages',
                    'environment',
                    'runtime',
                    'externalPaths',
                    'checks',
                    'workloads',
                ],
                [],
            ),
            inputs: ['@headers@'],
            lookups: Struct.Record(['missing', 'present', 'variables'], []),
        },
    ],
    solutions: {},
    failures: [],
}).split('"@headers@"');
const dotnet = `case "$1" in --version) echo 10.0.100; exit ;; esac\ncd "$2" || exit\nprintf '%s' '${BEFORE_HEADERS}'\nfind native -name '*.h' | grep -q . && printf '"native/**/*.h"'\nprintf '%s' '${AFTER_HEADERS}'`;

const uvMember = (name: string, dependencies = '') => `[project]\nname = "${name}"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${dependencies}`;
const uvLock = (root: string, ...members: readonly (readonly [name: string, source: string, dependency?: string])[]) =>
    [
        `version = 1\nrevision = 3\nrequires-python = ">=3.13"\n\n[manifest]\nmembers = [\n${[root, ...members.map(([name]) => name)].map((name) => `    "${name}",\n`).join('')}]\n`,
        ...[[root, '.'] as const, ...members].map(
            ([name, source, dependency]) =>
                `[[package]]\nname = "${name}"\nversion = "0.1.0"\nsource = { virtual = "${source}" }\n${dependency === undefined ? '' : `dependencies = [\n    { name = "${dependency}" },\n]\n\n[package.metadata]\nrequires-dist = [{ name = "${dependency}", virtual = "libs/${dependency}" }]\n`}`,
        ),
    ].join('\n');

const swiftTools = (...targets: readonly { readonly name: string; readonly dependencies?: readonly unknown[]; readonly pluginUsages?: readonly unknown[] }[]) => ({
    swift: `printf '%s' '${Formatter.formatJson({ name: 'Kit', platforms: [], products: [{ name: 'Kit', targets: ['Kit'], type: { library: ['automatic'] } }], dependencies: [], targets: targets.map((target) => ({ type: 'regular', exclude: [], resources: [], settings: [], dependencies: [], ...target })) })}'`,
    xcrun: 'case "$*" in *--find*) command -v swift ;; *) printf \'{ "compilerVersion": "Apple Swift version 6.4.4 (swiftlang-6.4.4)" }\' ;; esac',
    'xcode-select': 'pwd',
});
const SWIFT = { 'libs/kit/Package.swift': '// swift-tools-version: 6.4\nimport PackageDescription\n\nlet package = Package(name: "Kit", targets: [.target(name: "Kit")])\n', 'libs/kit/Sources/Kit/Kit.swift': 'public let kit = 1\n' };

const fixtures: Record.ReadonlyRecord<
    string,
    {
        readonly options?: object;
        readonly plain?: string;
        readonly files: Record.ReadonlyRecord<string, string>;
        readonly links?: Record.ReadonlyRecord<string, string>;
        readonly packages?: readonly string[];
        readonly tools?: Record.ReadonlyRecord<string, string>;
        readonly variables?: Record.ReadonlyRecord<string, string>;
    }
> = {
    '@rasm/nx-workspace': { files: { ...REPOSITORY, '.github/workflows/ci.yml': 'uses: actions/checkout@v4\n', 'flake.nix': '{ outputs = _: { }; }\n' } },
    '@rasm/nx-python': {
        options: { outputPath: '.artifacts/uv/{projectName}', environmentPath: '.cache/envs' },
        files: {
            'pyproject.toml': `${uvMember('workspace')}\n[tool.uv.workspace]\nmembers = ["libs/*"]\n\n[tool.pytest.ini_options]\npython_files = ["test_*.py"]\n`,
            'uv.lock': uvLock('workspace', ['words', 'libs/words'], ['reader', 'libs/reader', 'words']),
            'libs/words/pyproject.toml': uvMember('words'),
            'libs/words/words.py': 'WORD = "one"\n',
            'libs/reader/pyproject.toml': `${uvMember('reader', 'dependencies = ["words"]\n')}\n[tool.uv.sources]\nwords = { workspace = true }\n`,
            'libs/reader/test_reader.py': 'def test_reader() -> None:\n    pass\n',
            'python/pyproject.toml': `${uvMember('snakes')}\n[tool.uv.workspace]\nmembers = ["libs/deep/*"]\n`,
            'python/uv.lock': uvLock('snakes', ['core', 'libs/deep/core']),
            'python/libs/deep/core/pyproject.toml': uvMember('core'),
            'other/pyproject.toml': `${uvMember('other')}\n[tool.uv.workspace]\nmembers = ["cli"]\n`,
            'other/uv.lock': uvLock('other', ['cli', 'cli']),
            'other/cli/pyproject.toml': uvMember('cli'),
        },
    },
    '@rasm/nx-blender': {
        options: { testSupport: 'libs/session', suites: { 'libs/overlay': 'apps/marker/blender_manifest.toml' } },
        files: {
            'pyproject.toml': `${uvMember('workspace')}\n[tool.uv.workspace]\nmembers = ["libs/*", "tests/apps/*", "tests/probe"]\n`,
            'uv.lock': uvLock('workspace', ['session', 'libs/session'], ['overlay', 'libs/overlay'], ['marker-suite', 'tests/apps/marker'], ['probe', 'tests/probe']),
            'apps/marker/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nplatforms = ["linux-x64", "macos-arm64"]\n',
            'libs/session/pyproject.toml': uvMember('session'),
            'libs/overlay/pyproject.toml': uvMember('overlay'),
            'libs/overlay/test_overlay.py': 'def test_overlay():\n    pass\n',
            'tests/apps/marker/pyproject.toml': uvMember('marker-suite'),
            'tests/apps/marker/bench_panel.py': 'def test_panel(benchmark):\n    pass\n',
            'tests/probe/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "probe"\nversion = "1.2.3"\n',
            'tests/probe/pyproject.toml': uvMember('probe'),
            'tests/probe/test_registration.py': 'def test_registration():\n    pass\n',
        },
    },
    '@rasm/nx-swift': { files: SWIFT, tools: swiftTools({ name: 'Kit' }) },
    '@rasm/nx-rust': {
        files: {
            'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["libs/*"]\n',
            'libs/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\n',
            'libs/kit/src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n',
            'libs/cli/Cargo.toml': '[package]\nname = "cli"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\nkit = { path = "../kit", version = "0.1.0" }\n',
            'libs/cli/src/main.rs': 'fn main() {\n    println!("{}", kit::one());\n}\n',
            '.cargo/config.toml': '[build]\ntarget-dir = "target"\n',
            'rust-toolchain.toml': readFileSync(join(workspaceRoot, 'rust-toolchain.toml'), 'utf-8'),
        },
        variables: Record.getSomes({ RUSTUP_AUTO_INSTALL: Option.some('0'), RUSTUP_HOME: Option.fromUndefinedOr(process.env['RUSTUP_HOME']) }),
    },
    '@rasm/nx-cpp': {
        files: {
            'CMakePresets.json':
                '{ "version": 10, "include": ["cmake/presets.json"], "configurePresets": [{ "name": "default", "generator": "Ninja", "binaryDir": "${sourceDir}/build", "toolchainFile": "$env{TOOLCHAIN_FILE}" }], "buildPresets": [{ "name": "default", "configurePreset": "default" }], "testPresets": [{ "name": "default", "configurePreset": "default" }] }\n',
            'cmake/presets.json': '{ "version": 10 }\n',
            'cmake/toolchain.cmake': 'set(CMAKE_CXX_STANDARD 23)\n',
            'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nadd_subdirectory(libs/core)\nadd_subdirectory(apps/tool)\n',
            'libs/core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\n',
            'libs/core/core.cpp': 'int one() { return 1; }\n',
            'apps/tool/CMakeLists.txt': 'project(tool LANGUAGES CXX)\nadd_executable(tool main.cpp)\ntarget_link_libraries(tool PRIVATE core)\ntarget_include_directories(tool PRIVATE ../../shared)\n',
            'apps/tool/main.cpp': 'int main() { return 0; }\n',
            'shared/settings.h': '#define RESULT 0\n',
            'vcpkg.json': '{ "name": "kit", "dependencies": ["one-port"], "configuration": { "overlay-ports": ["ports"] } }\n',
            'ports/one-port/vcpkg.json': '{ "name": "one-port", "version": "1.0.0" }\n',
            'ports/one-port/portfile.cmake': '',
        },
        variables: { TOOLCHAIN_FILE: 'cmake/toolchain.cmake' },
    },
    '@rasm/nx-dotnet': { files: { 'apps/App/App.csproj': '<Project Sdk="Microsoft.NET.Sdk" />\n', 'apps/App/App.cs': 'class App;\n', 'native/one.h': 'int one();\n', 'native/two.h': 'int two();\n', 'native/one.c': 'int one() { return 1; }\n' }, tools: { dotnet } },
    '@rasm/nx-rhino': { files: { 'apps/App/App.csproj': '<Project Sdk="Microsoft.NET.Sdk" />\n', 'apps/App/App.cs': 'class App;\n', 'native/one.h': 'int one();\n' }, tools: { dotnet: dotnet.replaceAll('"targetExt":".dll"', '"targetExt":".rhp"').replaceAll('"publishable":false', '"publishable":true') } },
    '@rasm/nx-chrome': {
        options: { outputPath: '.artifacts/chrome/{projectName}' },
        files: {
            ...REPOSITORY,
            'apps/clipper/package.json': '{ "name": "@acme/clipper", "private": true }\n',
            'apps/clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.4" }\n',
            'apps/clipper/store.json': '{ "draft": true }\n',
            'apps/pages/package.json': '{ "name": "pages", "private": true, "devDependencies": { "@acme/clipper": "workspace:*" } }\n',
            'apps/pages/store.media.ts': 'export {};\n',
        },
    },
    '@rasm/nx-claude-code': {
        options: { outputPath: '.artifacts/{projectName}' },
        files: {
            ...REPOSITORY,
            '.claude-plugin/marketplace.json': '{ "name": "acme", "plugins": [] }\n',
            'libs/delegate/package.json': '{ "name": "@acme/delegate", "private": true }\n',
            'libs/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }\n',
            'tools/loose/.claude-plugin/plugin.json': '{ "name": "loose", "version": "0.1.0" }\n',
        },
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
    '@rasm/nx-uxp': {
        options: { outputPath: '.artifacts/uxp/{projectName}' },
        files: { ...REPOSITORY, 'apps/panel/package.json': '{ "name": "@acme/panel", "private": true }\n', 'apps/panel/manifest.json': '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }\n' },
    },
    '@rasm/nx-pulumi': {
        files: {
            ...REPOSITORY,
            'libs/infra/package.json': '{ "name": "infra", "main": "./stacks.mjs", "dependencies": { "shared": "workspace:*" }, "nx": { "metadata": { "pulumi": { "appConfig": "hosting.config.ts" } } } }\n',
            'libs/infra/Pulumi.json': '{ "name": "infra", "runtime": "nodejs" }\n',
            'libs/infra/stacks.mjs': "import 'shared';\n\nexport {};\n",
            'libs/shared/package.json': '{ "name": "shared", "exports": { ".": "./hosting.ts" } }\n',
            'libs/shared/hosting.ts': "export const mode = 'edge';\n",
            'apps/site/package.json': '{ "name": "site" }\n',
            'apps/site/hosting.config.ts': "import { mode } from '../../libs/shared/hosting.ts';\n\nexport default { mode };\n",
        },
        links: { 'node_modules/shared': 'libs/shared' },
    },
    '@rasm/nx-typescript': {
        options: { compiler: 'typescript', outputPath: '.artifacts/{projectName}' },
        files: {
            ...REPOSITORY,
            ...TYPED,
            'libs/base/package.json': '{ "name": "base", "version": "1.0.0", "exports": { "./*": "./*.ts" } }\n',
            'libs/base/index.ts': 'export const width = 1;\n',
            'libs/up/package.json': '{ "name": "up", "dependencies": { "base": "workspace:*" } }\n',
            'libs/up/index.ts': "import { width } from 'base/index';\n\nexport const up = width;\n",
            'libs/up/codegen.ts': "export default { generated: { source: { file: 'schema.txt' } } };\n",
            'libs/up/schema.txt': 'one\n',
        },
        links: { 'node_modules/base': 'libs/base' },
        packages: ['@typescript/native'],
    },
    '@rasm/nx-vite': {
        options: { outputPath: '.artifacts/vite/{projectName}' },
        plain: 'apps/plain',
        files: {
            ...REPOSITORY,
            ...TYPED,
            'apps/plain/package.json': '{ "name": "plain", "type": "module" }\n',
            'apps/plain/index.html': '<!doctype html>\n',
            'apps/plain/vite.config.ts': "export default { build: { outDir: '../../dist/plain' } };\n",
            'apps/web/package.json': '{ "name": "web", "type": "module", "dependencies": { "shared": "workspace:*" } }\n',
            'apps/web/index.html': '<!doctype html>\n',
            'apps/web/.env': 'VITE_TITLE=one\n',
            'apps/web/vite.config.ts': "import { outDir } from 'shared';\n\nexport default { build: { outDir, sourcemap: process.env.WEB_SOURCEMAP === 'true' }, define: { mode: process.env.WEB_MODE } };\n",
            'libs/shared/package.json': '{ "name": "shared", "type": "module", "exports": { ".": "./index.ts" } }\n',
            'libs/shared/index.ts': "export const outDir = 'dist';\n",
        },
        links: { 'node_modules/shared': 'libs/shared' },
        packages: ['vite'],
        variables: { WEB_MODE: 'edge' },
    },
    '@rasm/nx-vitest': {
        options: { outputPath: '.artifacts/vitest/{projectName}' },
        files: {
            ...REPOSITORY,
            'libs/lib/package.json': '{ "name": "lib", "type": "module" }\n',
            'libs/lib/vitest.config.ts': "import { setupFiles } from '../../shared/settings.ts';\n\nexport default { test: { setupFiles } };\n",
            'libs/lib/lib.test.ts': "import { test } from 'vitest';\n\ntest('passes', () => {});\n",
            'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
            'packages/a/project.json': '{ "name": "a" }\n',
            'packages/a/package.json': '{ "type": "module" }\n',
            'packages/a/a.test.ts': "import { test } from 'vitest';\n\ntest('passes', () => {});\n",
            'shared/settings.ts': "export const setupFiles = ['../../shared/setup.ts'];\n",
            'shared/setup.ts': 'export {};\n',
        },
        packages: ['vitest', 'vite'],
    },
    '@rasm/nx-playwright': {
        options: { outputPath: '.artifacts/playwright/{projectName}' },
        plain: 'apps/plain',
        files: {
            ...REPOSITORY,
            'apps/plain/package.json': '{ "name": "plain", "type": "commonjs" }\n',
            'apps/plain/playwright.config.js': "module.exports = { reporter: [['html', { outputFolder: '../../reports/plain' }], ['junit']] };\n",
            'apps/e2e/package.json': '{ "name": "e2e", "type": "commonjs" }\n',
            'apps/e2e/playwright.config.js':
                "require('../../shared/base.js');\nmodule.exports = { reporter: [['html', { outputFolder: '../../reports/e2e' }], ['junit']], testDir: '../../suites/e2e', webServer: { command: 'nx run site:' + (process.env.PW_TARGET ?? 'serve'), reuseExistingServer: true }, projects: [{ name: 'suite' }, { name: 'media', testMatch: '**/*.media.js', outputDir: '../../.artifacts/playwright/e2e/media' }] };\n",
            'apps/site/project.json': '{ "name": "site", "targets": { "serve": { "executor": "nx:noop", "continuous": true } } }\n',
            'shared/package.json': '{ "type": "commonjs" }\n',
            'shared/base.js': 'module.exports = {};\n',
            'suites/e2e/home.spec.js': "const { test } = require('@playwright/test');\n\ntest('passes', () => {});\n",
            'suites/e2e/tile.media.js': "const { test } = require('@playwright/test');\n\ntest('draws', () => {});\n",
        },
        packages: ['@playwright/test'],
        variables: { PW_TARGET: 'serve' },
    },
    '@rasm/nx-docker': { files: { ...REPOSITORY, 'apps/suite/package.json': '{ "name": "suite", "private": true, "devDependencies": { "testcontainers": "12.2.2" } }\n', 'apps/image/project.json': '{ "name": "image" }\n', 'apps/image/Dockerfile': 'FROM alpine:3.24\n' } },
    '@rasm/nx-metal': {
        options: { checks: ['**/*.metal'], includes: ['shared'], headers: ['shared/**/*.h'] },
        files: {
            ...SWIFT,
            '.config/metal.cfg': '-ffp-contract=off\n',
            'libs/kit/Sources/Kit/Metal/kit.metal': '#include "types.h"\n',
            'libs/kit/Sources/KitTypes/include/types.h': 'struct type { int x; };\n',
            'libs/kit/Sources/KitTypes/types.c': '#include "types.h"\n',
            'shared/primitives.h': 'struct primitive { int x; };\n',
            'shared/shader.metal': '#include <metal_stdlib>\n',
        },
        tools: swiftTools({ name: 'Kit', dependencies: [{ byName: ['KitTypes', null] }], pluginUsages: [{ plugin: ['MetalShaderPlugin', 'shaders'] }] }, { name: 'KitTypes' }),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { fixtures };
