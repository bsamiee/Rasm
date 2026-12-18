import testsLayoutRule from '@rasm/conformance/tests-layout/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { assert, describe, expect } from 'vitest';
import { runRule } from '#/run-rule';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = {
    support: { folder: 'tests/support', roots: ['cpp', 'dotnet', 'python', 'rust', 'swift', 'typescript'] },
    benchmarks: { folder: 'tests/benchmarks', roots: ['baselines', 'cpp', 'dotnet', 'ledger', 'python', 'rust', 'shell', 'swift', 'typescript'] },
    suites: ['tests/libs', 'tests/products', 'tests/tools'],
    python: { folder: 'tests/support/python', namespace: 'example' },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('tests-layout', () => {
    it('reads MSBuild declarations only in property and item groups at project scope', async ({ workspace }) => {
        const benchmark = 'tests/benchmarks/dotnet/Bench.csproj';
        const suite = 'tests/tools/dotnet/Tool.csproj';

        await expect(
            runRule(workspace, testsLayoutRule, OPTIONS, {
                files: {
                    [benchmark]: '<Project><PropertyGroup><OutputType>Exe</OutputType></PropertyGroup><ProjectExtensions><PropertyGroup><OutputType>Library</OutputType></PropertyGroup></ProjectExtensions></Project>',
                    [suite]: '<Project><ItemGroup><PackageReference Include="xunit" /></ItemGroup><ProjectExtensions><ItemGroup><PackageReference Include="BenchmarkDotNet" /></ItemGroup></ProjectExtensions></Project>',
                },
            }),
        ).resolves.toStrictEqual([]);
    });

    it('accepts language-first harnesses and executable benchmark suites including shell benchmarks', async ({ workspace }) => {
        await expect(
            runRule(workspace, testsLayoutRule, OPTIONS, {
                files: {
                    'tests/support/cpp/background/CMakeLists.txt': 'add_library(example-background STATIC background.cc)',
                    'tests/support/dotnet/Example.Benchmarking/Library.csproj': '<Project><PropertyGroup><OutputType>Library</OutputType></PropertyGroup></Project>',
                    'tests/support/python/testing/pyproject.toml': '[project]\nimport-namespaces = ["example"]\nimport-names = ["example.testing"]\n',
                    'tests/support/python/testing/__init__.py': '',
                    'tests/support/rust/testing/Cargo.toml': '[lib]\npath = "lib.rs"',
                    'tests/support/swift/TestSupport/Support.swift': '',
                    'tests/support/typescript/bench/fixture.ts': '',
                    'tests/benchmarks/baselines/core.json': '{}',
                    'tests/benchmarks/cpp/rhino/CMakeLists.txt': '# add_library(old STATIC old.cc)\n#[=[\nadd_library(comment STATIC old.cc)\n]=]\nmessage("\nadd_library(text STATIC old.cc)\n")\nmessage([==[\n]=]\nadd_library(bracket STATIC old.cc)\n]==])\nadd_executable(bench bench.cc)',
                    'tests/benchmarks/dotnet/rhino/Bench.csproj': '<Project><!-- <OutputType>Library</OutputType> --><PropertyGroup><OutputType>Exe</OutputType></PropertyGroup><ItemGroup><PackageReference Include="BenchmarkDotNet" /></ItemGroup></Project>',
                    'tests/benchmarks/ledger/report.json': '{}',
                    'tests/benchmarks/python/blender/pyproject.toml': '[project]\nname = "example-bench-blender"\n# [build-system]',
                    'tests/benchmarks/python/blender/bench_scene.py': '',
                    'tests/benchmarks/rust/mesh/Cargo.toml': '[package]\nname = "mesh"\n[[bench]]\nname = "mesh"',
                    'tests/benchmarks/shell/commands/bench.ts': '',
                    'tests/benchmarks/swift/Geometry/Geometry.swift': '',
                    'tests/benchmarks/typescript/nx/workspace.bench.ts': '',
                    'tests/benchmarks/typescript/nx/support.ts': '',
                    'tests/libs/typescript/data/benchmark.test.ts': '',
                    'tests/products/apps/blender/test_bench_scene.py': '',
                    'tests/tools/dotnet/Test.csproj': '<Project><!-- <PackageReference Include="BenchmarkDotNet" /> --><ItemGroup><PackageReference Include="xunit" /></ItemGroup></Project>',
                    'tests/e2e/portfolio/page.bench.ts': '',
                },
            }),
        ).resolves.toStrictEqual([]);
    });

    it('allows conditional OutputType Library stubs on non-host benchmarks while rejecting unconditional declarations', async ({ workspace }) => {
        await expect(
            runRule(workspace, testsLayoutRule, OPTIONS, {
                files: {
                    'tests/benchmarks/dotnet/Example.Metal/Example.Metal.Benchmarks.csproj': `<Project><PropertyGroup><OutputType Condition="'$(_MetalHost)' != 'true'">Library</OutputType></PropertyGroup></Project>`,
                    'tests/benchmarks/dotnet/Example.Metal/ConditionalGroup.csproj': `<Project><PropertyGroup Condition="'$(_MetalHost)' != 'true'"><OutputType>Library</OutputType></PropertyGroup></Project>`,
                },
            }),
        ).resolves.toStrictEqual([]);

        const violations = await runRule(workspace, testsLayoutRule, OPTIONS, {
            files: {
                'tests/benchmarks/dotnet/Example.Metal/Unconditional.csproj': '<Project><PropertyGroup><OutputType>Library</OutputType></PropertyGroup></Project>',
                'tests/benchmarks/dotnet/Example.Metal/EmptyCondition.csproj': '<Project><PropertyGroup><OutputType Condition="">Library</OutputType></PropertyGroup></Project>',
            },
        });

        assert.sameDeepMembers(violations, [
            { file: 'tests/benchmarks/dotnet/Example.Metal/EmptyCondition.csproj', message: 'benchmark manifests must not declare OutputType Library' },
            { file: 'tests/benchmarks/dotnet/Example.Metal/Unconditional.csproj', message: 'benchmark manifests must not declare OutputType Library' },
        ]);
    });

    it('accepts absent test trees and ignores gitignored caches', async ({ workspace }) => {
        await expect(runRule(workspace, testsLayoutRule, OPTIONS, {})).resolves.toStrictEqual([]);
        await expect(
            runRule(workspace, testsLayoutRule, OPTIONS, {
                files: { '.gitignore': 'node_modules/\n.cache/\n', 'tests/benchmarks/typescript/nx/node_modules/dependency/support/helper.ts': '', 'tests/libs/typescript/data/.cache/generated.bench.ts': '', 'tests/support/python/.gitignore': 'generated/\n', 'tests/support/python/generated/pyproject.toml': '' },
            }),
        ).resolves.toStrictEqual([]);
    });

    it.for([
        ['tests/support/blender', 'tests/support must contain only cpp, dotnet, python, rust, swift, typescript'],
        ['tests/benchmarks/adobe', 'tests/benchmarks must contain only baselines, cpp, dotnet, ledger, python, rust, shell, swift, typescript'],
        ['tests/benchmarks/typescript/adobe/harness', 'benchmark support and harness folders belong under tests/support'],
        ['tests/benchmarks/dotnet/rhino/Support', 'benchmark support and harness folders belong under tests/support'],
        ['tests/support/python/testing/example_testing', 'Python support package sources belong at the project root. Declare the example namespace in its manifest.'],
        ['tests/support/python/testing/example', 'Python support package sources belong at the project root. Declare the example namespace in its manifest.'],
    ] as const)('reports forbidden folder %s once for every file inside it', async ([file, message], { workspace }) => {
        await expect(runRule(workspace, testsLayoutRule, OPTIONS, { files: { [`${file}/first.txt`]: '', [`${file}/nested/second.txt`]: '' } })).resolves.toStrictEqual([{ file, message }]);
    });

    it.for([
        ['tests/support/cpp', '', 'tests/support must contain only cpp, dotnet, python, rust, swift, typescript'],
        ['tests/benchmarks/dotnet/rhino/Bench.csproj', '<Project><PropertyGroup><OutputType Condition="true"> Library </OutputType></PropertyGroup></Project>', 'benchmark manifests must not declare OutputType Library'],
        ['tests/benchmarks/python/libraries/pyproject.toml', '[build-system]\nrequires = ["uv_build"]', 'benchmark manifests must not declare [build-system]'],
        ['tests/benchmarks/rust/mesh/Cargo.toml', '[lib]\npath = "lib.rs"', 'benchmark manifests must not declare [lib]'],
        ['tests/benchmarks/cpp/graphics/CMakeLists.txt', 'ADD_LIBRARY (\n  fixture STATIC fixture.cc\n)', 'benchmark manifests must not call add_library'],
        ['tests/benchmarks/cpp/rhino/fixtures.cmake', 'add_library(fixture INTERFACE)', 'benchmark manifests must not call add_library'],
        ['tests/libs/typescript/data/mesh.bench.ts', '', 'benchmark files belong under tests/benchmarks'],
        ['tests/products/apps/blender/bench_scene.py', '', 'benchmark files belong under tests/benchmarks'],
        ['tests/tools/nx/graph/workspace.bench.mts', '', 'benchmark files belong under tests/benchmarks'],
        ['tests/products/dotnet/Directory.Build.targets', "<Project><ItemGroup><PackageReference Version='0.16.0' Include='BenchmarkDotNet.Annotations' /></ItemGroup></Project>", 'BenchmarkDotNet package references belong under tests/benchmarks or tests/support'],
        ['tests/tools/dotnet/Tool.csproj', '<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003"><ItemGroup><PackageReference Update="BenchmarkDotNet" /></ItemGroup></Project>', 'BenchmarkDotNet package references belong under tests/benchmarks or tests/support'],
        ['tests/tools/dotnet/Directory.Build.props', '<Project><ItemGroup><PackageReference Include="xunit; BenchmarkDotNet" /></ItemGroup></Project>', 'BenchmarkDotNet package references belong under tests/benchmarks or tests/support'],
    ] as const)('reports layout violation at %s', async ([file, content, message], { workspace }) => {
        await expect(runRule(workspace, testsLayoutRule, OPTIONS, { files: { [file]: content } })).resolves.toStrictEqual([{ file, message }]);
    });

    it.for([
        ['tests/benchmarks/dotnet/Bench.csproj', '<Project>', 'MSBuild XML'],
        ['tests/benchmarks/python/pyproject.toml', '[build-system', 'TOML'],
    ] as const)('reports manifest %s that does not parse', async ([file, content, format], { workspace }) => {
        const unparsed: unknown = expect.stringMatching(new RegExp(`^does not parse as ${format}, .+`, 'v'));

        await expect(runRule(workspace, testsLayoutRule, OPTIONS, { files: { [file]: content } })).resolves.toStrictEqual([{ file, message: unparsed }]);
    });

    it.for([
        ['[project]\nimport-namespaces = ["example", "other"]\nimport-names = ["example.blender_host"]', 'Python support manifests must declare project.import-namespaces = ["example"]'],
        ['[project]\nimport-namespaces = ["example"]\nimport-names = ["example_blender_host"]', 'Python support manifests must declare one project.import-names entry below example'],
    ] as const)('reports wrong Python namespace declaration: %s', async ([content, message], { workspace }) => {
        const file = 'tests/support/python/blender_host/pyproject.toml';

        await expect(runRule(workspace, testsLayoutRule, OPTIONS, { files: { [file]: content } })).resolves.toStrictEqual([{ file, message }]);
    });
});
