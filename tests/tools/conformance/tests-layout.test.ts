import { mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { resolveRule } from '@nx/conformance/resolve-rule';
import type { Record } from 'effect';
import { assert, describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = {
    supportLanguages: ['cpp', 'dotnet', 'python', 'rust', 'swift', 'typescript'],
    benchmarkRoots: ['baselines', 'cpp', 'dotnet', 'ledger', 'python', 'rust', 'swift', 'typescript'],
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const { data, error } = await resolveRule({ rule: './tools/conformance/tests-layout/rule.ts', options: OPTIONS });
assert(data !== null, String(error));
const report = reported(data.ruleModule, OPTIONS);
const checked = (files: Record.ReadonlyRecord<string, string>, setup?: (root: string) => void) => report({ projects: {}, files, ...(setup !== undefined && { setup }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('tests-layout', () => {
    it('accepts language-first harnesses and executable benchmark suites apart from unit and integration tests', async () => {
        await expect(
            checked({
                'tests/support/cpp/background/CMakeLists.txt': 'add_library(rasm-background STATIC background.cc)',
                'tests/support/dotnet/Rasm.Benchmarking/Library.csproj': '<Project><PropertyGroup><OutputType>Library</OutputType></PropertyGroup></Project>',
                'tests/support/python/testing/pyproject.toml': '[project]\nimport-namespaces = ["rasm"]\n[tool.uv.build-backend]\nmodule-root = ""\n',
                'tests/support/python/testing/rasm/testing/__init__.py': '',
                'tests/support/rust/testing/Cargo.toml': '[lib]\npath = "lib.rs"',
                'tests/support/swift/TestSupport/Support.swift': '',
                'tests/support/typescript/bench/fixture.ts': '',
                'tests/benchmarks/baselines/core.json': '{}',
                'tests/benchmarks/cpp/rhino/CMakeLists.txt': '# add_library(old STATIC old.cc)\n#[=[\nadd_library(comment STATIC old.cc)\n]=]\nmessage("\nadd_library(text STATIC old.cc)\n")\nadd_executable(bench bench.cc)',
                'tests/benchmarks/dotnet/rhino/Bench.csproj': '<Project><!-- <OutputType>Library</OutputType> --><PropertyGroup><OutputType>Exe</OutputType></PropertyGroup><ItemGroup><PackageReference Include="BenchmarkDotNet" /></ItemGroup></Project>',
                'tests/benchmarks/ledger/report.json': '{}',
                'tests/benchmarks/python/blender/pyproject.toml': '[project]\nname = "rasm-bench-blender"\n# [build-system]',
                'tests/benchmarks/python/blender/bench_scene.py': '',
                'tests/benchmarks/rust/mesh/Cargo.toml': '[package]\nname = "mesh"\n[[bench]]\nname = "mesh"',
                'tests/benchmarks/swift/Geometry/Geometry.swift': '',
                'tests/benchmarks/typescript/nx/workspace.bench.ts': '',
                'tests/benchmarks/typescript/nx/support.ts': '',
                'tests/libs/typescript/data/benchmark.test.ts': '',
                'tests/products/apps/blender/test_bench_scene.py': '',
                'tests/tools/dotnet/Test.csproj': '<Project><!-- <PackageReference Include="BenchmarkDotNet" /> --><ItemGroup><PackageReference Include="xunit" /></ItemGroup></Project>',
                'tests/e2e/portfolio/page.bench.ts': '',
            }),
        ).resolves.toStrictEqual([]);
    });

    it('allows conditional OutputType Library stubs on non-host benchmarks while rejecting unconditional declarations', async () => {
        await expect(
            checked({
                'tests/benchmarks/dotnet/Rasm.Metal/Rasm.Metal.Benchmarks.csproj': `<Project><PropertyGroup><OutputType Condition="'$(_MetalHost)' != 'true'">Library</OutputType></PropertyGroup></Project>`,
                'tests/benchmarks/dotnet/Rasm.Metal/ConditionalGroup.csproj': `<Project><PropertyGroup Condition="'$(_MetalHost)' != 'true'"><OutputType>Library</OutputType></PropertyGroup></Project>`,
            }),
        ).resolves.toStrictEqual([]);

        await expect(
            checked({
                'tests/benchmarks/dotnet/Rasm.Metal/Unconditional.csproj': '<Project><PropertyGroup><OutputType>Library</OutputType></PropertyGroup></Project>',
                'tests/benchmarks/dotnet/Rasm.Metal/EmptyCondition.csproj': '<Project><PropertyGroup><OutputType Condition="">Library</OutputType></PropertyGroup></Project>',
            }),
        ).resolves.toStrictEqual([
            { file: 'tests/benchmarks/dotnet/Rasm.Metal/EmptyCondition.csproj', message: 'benchmark manifests must not declare OutputType Library' },
            { file: 'tests/benchmarks/dotnet/Rasm.Metal/Unconditional.csproj', message: 'benchmark manifests must not declare OutputType Library' },
        ]);
    });

    it('accepts absent test trees', async () => {
        await expect(checked({})).resolves.toStrictEqual([]);
    });

    it('ignores generated dependencies and caches', async () => {
        await expect(
            checked({
                '.gitignore': 'node_modules/\n.cache/\n',
                'tests/benchmarks/typescript/nx/node_modules/dependency/support/helper.ts': '',
                'tests/libs/typescript/data/.cache/generated.bench.ts': '',
                'tests/support/python/.gitignore': 'generated/\n',
                'tests/support/python/generated/pyproject.toml': '',
            }),
        ).resolves.toStrictEqual([]);
    });

    it.each([
        ['tests/support/blender', 'tests/support must contain only configured language roots'],
        ['tests/benchmarks/adobe', 'tests/benchmarks must contain only configured benchmark roots'],
        ['tests/benchmarks/python/blender/support', 'benchmark support and harness folders belong under tests/support'],
        ['tests/benchmarks/typescript/adobe/harness', 'benchmark support and harness folders belong under tests/support'],
        ['tests/benchmarks/dotnet/rhino/Support', 'benchmark support and harness folders belong under tests/support'],
        ['tests/support/python/testing/rasm_testing', 'Python support packages must use the rasm namespace instead of flat rasm_* folders'],
    ])('reports forbidden folder %s once even without a project or files', async (file, message) => {
        await expect(
            checked({}, (root) => {
                mkdirSync(join(root, file), { recursive: true });
            }),
        ).resolves.toStrictEqual([{ file, message }]);
    });

    it.each([
        ['tests/support/cpp', '', 'tests/support must contain only configured language roots'],
        ['tests/benchmarks/rust', '', 'tests/benchmarks must contain only configured benchmark roots'],
        ['tests/benchmarks/dotnet/rhino/Bench.csproj', '<Project><PropertyGroup><OutputType Condition="true"> Library </OutputType></PropertyGroup></Project>', 'benchmark manifests must not declare OutputType Library'],
        ['tests/benchmarks/dotnet/rhino/Directory.Build.props', '<Project><PropertyGroup><OutputType>Library</OutputType></PropertyGroup></Project>', 'benchmark manifests must not declare OutputType Library'],
        ['tests/benchmarks/python/libraries/pyproject.toml', '[build-system]\nrequires = ["uv_build"]', 'benchmark manifests must not declare [build-system]'],
        ['tests/benchmarks/rust/mesh/Cargo.toml', '[lib]\npath = "lib.rs"', 'benchmark manifests must not declare [lib]'],
        ['tests/benchmarks/cpp/graphics/CMakeLists.txt', 'ADD_LIBRARY (\n  fixture STATIC fixture.cc\n)', 'benchmark manifests must not call add_library'],
        ['tests/benchmarks/cpp/rhino/fixtures.cmake', 'add_library(fixture INTERFACE)', 'benchmark manifests must not call add_library'],
        ['tests/libs/typescript/data/mesh.bench.ts', '', 'benchmark files belong under tests/benchmarks'],
        ['tests/products/apps/blender/bench_scene.py', '', 'benchmark files belong under tests/benchmarks'],
        ['tests/tools/nx/graph/workspace.bench.mts', '', 'benchmark files belong under tests/benchmarks'],
        ['tests/libs/dotnet/geometry/Test.csproj', '<Project><ItemGroup><PackageReference Include="BenchmarkDotNet" Version="0.16.0" /></ItemGroup></Project>', 'BenchmarkDotNet package references belong under tests/benchmarks or tests/support'],
        ['tests/products/dotnet/Directory.Build.targets', "<Project><ItemGroup><PackageReference Version='0.16.0' Include='BenchmarkDotNet.Annotations' /></ItemGroup></Project>", 'BenchmarkDotNet package references belong under tests/benchmarks or tests/support'],
        ['tests/tools/dotnet/Tool.csproj', '<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003"><ItemGroup><PackageReference Update="BenchmarkDotNet" /></ItemGroup></Project>', 'BenchmarkDotNet package references belong under tests/benchmarks or tests/support'],
        ['tests/tools/dotnet/Directory.Build.props', '<Project><ItemGroup><PackageReference Include="xunit; BenchmarkDotNet" /></ItemGroup></Project>', 'BenchmarkDotNet package references belong under tests/benchmarks or tests/support'],
        ['tests/support/python/testing/rasm/__init__.py', '', 'Python support rasm namespaces must be implicit (PEP 420)'],
    ])('reports the layout violation at %s', async (file, content, message) => {
        await expect(checked({ [file]: content })).resolves.toStrictEqual([{ file, message }]);
    });

    it.each([
        ['tests/benchmarks/dotnet/Bench.csproj', '<Project>', 'MSBuild XML'],
        ['tests/benchmarks/python/pyproject.toml', '[build-system', 'TOML'],
        ['tests/support/python/testing/pyproject.toml', '[project', 'TOML'],
    ])('reports malformed manifest %s', async (file, content, format) => {
        const violations = await checked({ [file]: content });

        expect(violations).toHaveLength(1);
        expect(violations[0]?.file).toBe(file);
        expect(violations[0]?.message).toContain(`does not parse as ${format},`);
    });

    it.each([
        ['[project]\nimport-namespaces = ["other"]\n[tool.uv.build-backend]\nmodule-root = ""', 'Python support manifests must declare project.import-namespaces = ["rasm"]'],
        ['[project]\nimport-namespaces = ["rasm", "other"]\n[tool.uv.build-backend]\nmodule-root = ""', 'Python support manifests must declare project.import-namespaces = ["rasm"]'],
        ['[tool.uv.build-backend]\nmodule-root = ""', 'Python support manifests must declare project.import-namespaces = ["rasm"]'],
        ['[project]\nimport-namespaces = ["rasm"]\n[tool.uv.build-backend]\nmodule-root = "src"', 'Python support manifests must declare tool.uv.build-backend.module-root = ""'],
        ['[project]\nimport-namespaces = ["rasm"]', 'Python support manifests must declare tool.uv.build-backend.module-root = ""'],
    ])('reports each independently missing or wrong Python namespace declaration: %s', async (content, message) => {
        const file = 'tests/support/python/blender-host/pyproject.toml';

        await expect(checked({ [file]: content })).resolves.toStrictEqual([{ file, message }]);
    });

    it('reports all findings across unrelated roots and both invalid namespace declarations without duplicate folder diagnostics', async () => {
        const expected = [
            { file: 'tests/support/legacy', message: 'tests/support must contain only configured language roots' },
            { file: 'tests/benchmarks/typescript/nx/harness', message: 'benchmark support and harness folders belong under tests/support' },
            { file: 'tests/libs/typescript/data/mesh.bench.ts', message: 'benchmark files belong under tests/benchmarks' },
            { file: 'tests/support/python/testing/pyproject.toml', message: 'Python support manifests must declare project.import-namespaces = ["rasm"]' },
            { file: 'tests/support/python/testing/pyproject.toml', message: 'Python support manifests must declare tool.uv.build-backend.module-root = ""' },
        ];
        const violations = await checked({
            'tests/support/legacy/one.ts': '',
            'tests/support/legacy/two.ts': '',
            'tests/benchmarks/typescript/nx/harness/one.ts': '',
            'tests/benchmarks/typescript/nx/harness/two.ts': '',
            'tests/libs/typescript/data/mesh.bench.ts': '',
            'tests/support/python/testing/pyproject.toml': '[project]\nname = "rasm-testing"',
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });
});
