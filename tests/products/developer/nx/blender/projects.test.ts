import { readFileSync } from 'node:fs';
import blender from '@rasm/nx-blender';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Formatter, Record, Schema, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { readNxJson } from 'nx/src/config/nx-json';
import { createProjectFileMapUsingProjectGraph } from 'nx/src/project-graph/file-map-utils';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    get platform() {
        return host.platform;
    },
}));

// --- [CONSTANTS] -----------------------------------------------------------------------

const host = vi.hoisted((): { platform: NodeJS.Platform } => ({ platform: 'darwin' }));

const MANIFEST = (id: string, version = '1.2.3', extra = '') => `schema_version = "1.0.0"\nid = "${id}"\nversion = "${version}"\n${extra}`;

const Workflow = Schema.Struct({
    jobs: Schema.Record(
        Schema.String,
        Schema.Struct({
            steps: Schema.Array(
                Schema.Struct({
                    run: Schema.optionalKey(Schema.String),
                    env: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
                }),
            ),
        }),
    ),
});

const Published = Schema.Struct({
    credentials: Schema.Array(Schema.String),
    commands: Schema.Array(Schema.String),
});

const CheckOptions = Schema.Struct({
    commands: Schema.Array(
        Schema.Struct({
            command: Schema.Array(Schema.String),
            cwd: Schema.String,
        }),
    ),
    parallel: Schema.Boolean,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender project inference', () => {
    it('infers extensions from blender_manifest.toml with zero fabricated tags and derives release, check, install, attach, clean, and publish', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
                'libs/python/blender/uv.lock': 'version = 1\n',
                'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*"]\n',
                'products/apps/blender/darkroom/blender_manifest.toml': MANIFEST('darkroom', '0.1.0', 'platforms = ["linux-x64", "macos-arm64"]\n'),
                'products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom"\nversion = "0.1.0"\n',
                'tools/blender_manifest.toml': MANIFEST('marker_tools'),
            })
            .graph(blender);

        const darkroom = graph.nodes['rasm-darkroom']?.data;
        const marker = graph.nodes['marker_tools']?.data;
        const check = Schema.decodeUnknownSync(CheckOptions)(darkroom?.targets?.['check']?.options);

        expect({
            darkroom: {
                tags: darkroom?.tags,
                metadata: darkroom?.metadata,
                targets: Record.keys(darkroom?.targets ?? {}).toSorted(),
                checkExecutor: darkroom?.targets?.['check']?.executor,
                checkParallel: check.parallel,
                checkEndsWith: check.commands[0]?.command.slice(-2),
            },
            marker: {
                tags: marker?.tags,
                metadata: marker?.metadata,
                packDependsOn: marker?.targets?.['pack']?.dependsOn,
            },
        }).toStrictEqual({
            darkroom: {
                tags: ['release'],
                metadata: { technologies: ['blender'], platforms: ['darwin', 'linux'] },
                targets: ['attach', 'check', 'clean', 'install', 'nx-release-publish', 'pack'],
                checkExecutor: '@rasm/nx:run',
                checkParallel: true,
                checkEndsWith: ['validate', 'products/apps/blender/darkroom'],
            },
            marker: {
                tags: ['release'],
                metadata: { technologies: ['blender'] },
                packDependsOn: undefined,
            },
        });
        expect(darkroom?.targets?.['pack']).toMatchObject({
            executor: '@rasm/nx-blender:pack',
            cache: true,
            dependsOn: ['^build{,--*}'],
            options: { workspace: 'libs/python/blender' },
        });
    });

    it('discovers 20 glob-matched products across an external uv workspace with zero per-product config and respects exclude patterns', async ({ workspace }) => {
        const products = Record.fromEntries(
            Array.from({ length: 20 }, (_, index) => {
                const slug = `addon_${String(index + 1).padStart(2, '0')}`;
                return [[`products/apps/blender/${slug}/blender_manifest.toml`, MANIFEST(slug, '0.2.0')] as const, [`products/apps/blender/${slug}/pyproject.toml`, `[project]\nname = "pkg-${slug}"\nversion = "0.2.0"\n`] as const];
            }).flat(),
        );
        const graph = await workspace
            .write({
                'libs/python/blender/uv.lock': 'version = 1\n',
                'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*"]\nexclude = ["../../../products/apps/blender/addon_20"]\n',
                ...products,
            })
            .graph(blender);

        expect(Record.keys(graph.nodes).filter((name) => name.startsWith('pkg-addon_'))).toHaveLength(20);
        expect(graph.nodes['pkg-addon_01']?.data.targets?.['pack']?.options).toMatchObject({ workspace: 'libs/python/blender' });
        expect(graph.nodes['pkg-addon_19']?.data.targets?.['pack']?.options).toMatchObject({ workspace: 'libs/python/blender' });
        expect(graph.nodes['pkg-addon_20']?.data.targets?.['pack']?.options).not.toHaveProperty('workspace');
    });

    it('detects probe extensions from co-located test/bench scripts, tags bench:host with metadata.host, and suppresses release, attach, install, and publish', async ({ workspace }) => {
        workspace.write({
            'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
            'libs/python/blender/uv.lock': 'version = 1\n',
            'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../tests/libs/python/blender/*"]\n',
            'tests/libs/python/blender/extension/blender_manifest.toml': MANIFEST('rasm_extension_tests', '0.1.0'),
            'tests/libs/python/blender/extension/pyproject.toml': '[project]\nname = "rasm-extension-tests"\nversion = "0.1.0"\n',
            'tests/libs/python/blender/extension/test_registration.py': 'def test_reg(): pass\n',
            'tests/libs/python/blender/extension/bench_load.py': 'def test_bench(benchmark): pass\n',
        });
        const withoutSupport = await workspace.graph(blender);
        const graph = await workspace.graph(blender, { testSupport: 'tests/support/python/blender-host', baselinesPath: 'tests/benchmarks/baselines/blender' });

        const probe = graph.nodes['rasm-extension-tests']?.data;

        expect({
            withoutSupportRelease: withoutSupport.nodes['rasm-extension-tests']?.data.release,
            withoutSupportTargets: Record.keys(withoutSupport.nodes['rasm-extension-tests']?.data.targets ?? {}).toSorted(),
            tags: probe?.tags,
            metadata: probe?.metadata,
            release: probe?.release,
            targets: Record.keys(probe?.targets ?? {}).toSorted(),
        }).toStrictEqual({
            withoutSupportRelease: undefined,
            withoutSupportTargets: ['check', 'clean', 'pack'],
            tags: ['bench:host'],
            metadata: { technologies: ['blender'], host: 'blender' },
            release: undefined,
            targets: ['bench', 'check', 'clean', 'pack', 'test-host'],
        });
        expect(probe?.targets?.['test-host']).toMatchObject({
            executor: '@rasm/nx-blender:test-host',
            cache: false,
            parallelism: false,
            dependsOn: ['pack'],
            options: { manifest: 'tests/libs/python/blender/extension/blender_manifest.toml', workspace: 'libs/python/blender', testSupport: 'tests/support/python/blender-host', mode: 'headless' },
            configurations: { ui: { mode: 'ui' } },
        });
        expect(probe?.targets?.['bench']).toMatchObject({
            executor: '@rasm/nx-blender:test-host',
            cache: false,
            parallelism: false,
            dependsOn: ['pack'],
            options: { mode: 'bench', baselinesDir: 'tests/benchmarks/baselines/blender' },
            configurations: {
                update: { mode: 'bench', updateBaseline: true },
                gpu: { mode: 'bench', gpuBackend: 'auto', debugCycles: true },
                viewport: { mode: 'viewport', gpuBackend: 'auto' },
                smoke: { mode: 'bench', smoke: true },
            },
        });
    });

    it('infers mirrored and explicit external host test suites wired to their owning extension pack target', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'libs/python/blender/uv.lock': 'version = 1\n',
                'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*", "../../../tests/products/apps/blender/*", "../../../tests/benchmarks/python/blender/*", "../../../tests/support/python/blender-host", "../../../custom-suite"]\n',
                'products/apps/blender/darkroom/blender_manifest.toml': MANIFEST('darkroom', '0.1.0'),
                'products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom"\nversion = "0.1.0"\n',
                'tests/products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom-tests"\nversion = "0.1.0"\n',
                'tests/products/apps/blender/darkroom/test_queue.py': 'def test_q(): pass\n',
                'tests/benchmarks/python/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom-bench"\nversion = "0.1.0"\n',
                'tests/benchmarks/python/blender/darkroom/bench_queue.py': 'def test_bench(benchmark): pass\n',
                'tests/support/python/blender-host/pyproject.toml': '[project]\nname = "rasm-blender-host"\nversion = "0.1.0"\n',
                'tests/support/python/blender-host/probe_extension/blender_manifest.toml': MANIFEST('probe_extension', '0.1.0'),
                'tests/benchmarks/python/blender/extension/pyproject.toml': '[project]\nname = "rasm-blender-bench"\nversion = "0.1.0"\n',
                'tests/benchmarks/python/blender/extension/bench_load.py': 'def test_bench(benchmark): pass\n',
                'custom-suite/pyproject.toml': '[project]\nname = "darkroom-tests"\nversion = "0.1.0"\n',
                'custom-suite/test_overlay.py': 'def test_o(): pass\n',
            })
            .graph(blender, {
                testSupport: 'tests/support/python/blender-host',
                suites: { 'custom-suite': 'products/apps/blender/darkroom/blender_manifest.toml', 'tests/benchmarks/python/blender/darkroom': 'products/apps/blender/darkroom/blender_manifest.toml', 'tests/benchmarks/python/blender/extension': 'tests/support/python/blender-host/probe_extension/blender_manifest.toml' },
            });

        const mirrored = graph.nodes['rasm-darkroom-tests']?.data;
        const explicit = graph.nodes['darkroom-tests']?.data;

        expect({
            implicitDependencies: mirrored?.implicitDependencies,
            tags: mirrored?.tags,
            metadata: mirrored?.metadata,
            targets: Record.keys(mirrored?.targets ?? {}).toSorted(),
            dependsOn: mirrored?.targets?.['test-host']?.dependsOn,
        }).toStrictEqual({
            implicitDependencies: ['rasm-darkroom'],
            tags: [],
            metadata: { technologies: ['blender'], host: 'blender' },
            targets: ['test-host'],
            dependsOn: [{ projects: ['directory:products/apps/blender/darkroom'], target: 'pack' }],
        });
        expect(mirrored?.targets?.['test-host']?.options).toMatchObject({ mode: 'headless', workspace: 'libs/python/blender', testSupport: 'tests/support/python/blender-host' });
        expect(explicit?.targets?.['test-host']?.options).toMatchObject({ mode: 'headless', workspace: 'libs/python/blender', testSupport: 'tests/support/python/blender-host' });
        expect({
            darkroom: graph.nodes['rasm-darkroom-bench']?.data.targets?.['bench'],
            extension: graph.nodes['rasm-blender-bench']?.data.targets?.['bench'],
            probe: graph.nodes['probe_extension']?.data.targets?.['pack'],
        }).toMatchObject({
            darkroom: {
                dependsOn: [{ projects: ['directory:products/apps/blender/darkroom'], target: 'pack' }],
                options: { mode: 'bench', suitePackage: 'rasm-darkroom-bench', workspace: 'libs/python/blender' },
            },
            extension: {
                dependsOn: [{ projects: ['directory:tests/support/python/blender-host/probe_extension'], target: 'pack' }],
                options: { mode: 'bench', suitePackage: 'rasm-blender-bench', workspace: 'libs/python/blender' },
            },
            probe: { options: { workspace: 'libs/python/blender' } },
        });
    });

    it('honors custom target name overrides and rejects an empty target name', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'tools/blender_manifest.toml': MANIFEST('marker_tools'),
            })
            .graph(blender, {
                packTargetName: 'bundle',
                checkTargetName: 'validate',
                installTargetName: 'deploy-local',
                cleanTargetName: 'wipe',
                attachTargetName: 'upload-gh',
            });

        expect(Record.keys(graph.nodes['marker_tools']?.data.targets ?? {}).toSorted()).toStrictEqual(['deploy-local', 'nx-release-publish', 'upload-gh', 'validate', 'wipe', 'bundle'].toSorted());
        expect(graph.nodes['marker_tools']?.data.targets?.['deploy-local']?.dependsOn).toStrictEqual(['bundle']);
        expect(graph.nodes['marker_tools']?.data.targets?.['nx-release-publish']?.dependsOn).toStrictEqual(['bundle']);
        await expect(workspace.graph(blender, { packTargetName: '' })).rejects.toSatisfy(refused(/packTargetName/u));
    });

    it('infers identical targets across darwin, linux, and win32', async ({ workspace }) => {
        workspace.write({
            'uv.lock': 'version = 1\n',
            'pyproject.toml': '[tool.uv.workspace]\nmembers = ["tools"]\n',
            'tools/blender_manifest.toml': MANIFEST('marker_tools', '1.2.3', 'platforms = ["linux-x64", "macos-arm64", "windows-x64"]\n'),
            'tools/pyproject.toml': '[project]\nname = "marker_tools"\nversion = "1.2.3"\n',
        });
        const targetsOn = async (os: NodeJS.Platform) => {
            host.platform = os;
            const { nodes } = await workspace.graph(blender);
            return Record.map(nodes, ({ data }) => data.targets ?? {});
        };

        const darwin = await targetsOn('darwin');
        const linux = await targetsOn('linux');
        const windows = await targetsOn('win32');

        expect([linux, windows]).toStrictEqual([darwin, darwin]);
    });

    it('reuses cached inference on warm passes and invalidates when blender_manifest.toml changes', async ({ workspace }) => {
        workspace.write({
            'tools/blender_manifest.toml': MANIFEST('marker_tools', '1.0.0', 'platforms = ["macos-arm64"]\n'),
        });
        const cold = await workspace.graph(blender);
        const warm = await workspace.graph(blender);

        workspace.write({
            'tools/blender_manifest.toml': MANIFEST('marker_tools', '1.0.0', 'platforms = ["linux-x64"]\n'),
        });
        const invalidated = await workspace.graph(blender);

        expect(warm.nodes['marker_tools']?.data.metadata).toStrictEqual(cold.nodes['marker_tools']?.data.metadata);
        expect(cold.nodes['marker_tools']?.data.metadata).toStrictEqual({ technologies: ['blender'], platforms: ['darwin'] });
        expect(invalidated.nodes['marker_tools']?.data.metadata).toStrictEqual({ technologies: ['blender'], platforms: ['linux'] });
    });

    it('merges check commands cleanly with another @rasm/nx:run check target on the same project', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'tools/blender_manifest.toml': MANIFEST('marker_tools'),
                'tools/project.json': Formatter.formatJson({
                    name: 'marker_tools',
                    targets: {
                        check: {
                            executor: '@rasm/nx:run',
                            options: {
                                commands: ['...', { command: ['ruff', 'check', 'tools'], cwd: '.' }],
                                parallel: true,
                            },
                        },
                    },
                }),
            })
            .graph(blender);

        const merged = Schema.decodeUnknownSync(CheckOptions)(graph.nodes['marker_tools']?.data.targets?.['check']?.options);

        expect({
            parallel: merged.parallel,
            commands: merged.commands.map(({ command, cwd }) => ({ head: command[0], tail: command.slice(-2), cwd })),
        }).toStrictEqual({
            parallel: true,
            commands: [
                { head: 'uv', tail: ['validate', 'tools'], cwd: '.' },
                { head: 'ruff', tail: ['check', 'tools'], cwd: '.' },
            ],
        });
    });

    it('refuses a malformed blender_manifest.toml', async ({ workspace }) => {
        workspace.write({ 'tools/blender_manifest.toml': 'id = "broken\n' });

        await expect(workspace.graph(blender)).rejects.toSatisfy(refused(/^tools\/blender_manifest\.toml: undecodable/u));
    });

    it('releases non-probe extensions through tag:release and aligns store credentials with release.yml', async ({ workspace }) => {
        const workflow = Effect.fromResult(Yaml.parse(readFileSync(new URL('../../../../../.github/workflows/release.yml', import.meta.url), 'utf-8')));
        const { jobs } = await workflow.pipe(Effect.flatMap(Schema.decodeUnknownEffect(Workflow)), Effect.runPromise);
        const workflowVars = new Set(
            Record.values(jobs)
                .flatMap(({ steps }) => steps)
                .filter(({ run }) => run?.startsWith('nx run-many --targets=nx-release-publish'))
                .flatMap(({ env = {} }) => Record.keys(env)),
        );
        const graph = await workspace
            .write({
                'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
                'tools/blender_manifest.toml': MANIFEST('marker_tools'),
                'probe/blender_manifest.toml': MANIFEST('probe_tools'),
                'probe/test_smoke.py': 'def test_smoke(): pass\n',
            })
            .graph(blender);

        const { nxReleaseConfig } = await createNxReleaseConfig(graph, await createProjectFileMapUsingProjectGraph(graph), readNxJson(workspace.root).release);
        const published = Schema.decodeUnknownSync(Published)(graph.nodes['marker_tools']?.data.targets?.['nx-release-publish']?.options);

        expect(
            Record.values(nxReleaseConfig?.groups ?? {})
                .flatMap(({ projects }) => projects)
                .toSorted(),
        ).toStrictEqual(['marker_tools']);
        expect(published.credentials).toStrictEqual(['BLENDER_EXTENSIONS_TOKEN']);
        expect(published.credentials.filter((variable) => !workflowVars.has(variable))).toStrictEqual([]);
        expect(published.commands[0]).toContain('/api/v1/extensions/marker_tools/versions/upload/');
    });

    it('applies custom credential and storeUrl options to nx-release-publish and versionActionsOptions', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'tools/blender_manifest.toml': MANIFEST('marker_tools'),
            })
            .graph(blender, { credential: 'CUSTOM_BLENDER_TOKEN', storeUrl: 'https://addons.example.test/' });

        const node = graph.nodes['marker_tools']?.data;
        const published = Schema.decodeUnknownSync(Published)(node?.targets?.['nx-release-publish']?.options);

        expect(published.credentials).toStrictEqual(['CUSTOM_BLENDER_TOKEN']);
        expect(published.commands[0]).toContain('--variable %CUSTOM_BLENDER_TOKEN');
        expect(published.commands[0]).toContain('https://addons.example.test/api/v1/extensions/marker_tools/versions/upload/');
        expect(node?.release?.version?.versionActionsOptions).toStrictEqual({ storeUrl: 'https://addons.example.test/' });
        expect(Struct.keys(node?.targets ?? {})).toContain('attach');
    });
});
