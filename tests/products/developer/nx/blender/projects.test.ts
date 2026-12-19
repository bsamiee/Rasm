import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import blender from '@rasm/nx-blender';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Struct } from 'effect';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DELIVERY = ['attach', 'install', 'nx-release-publish'];
const PANEL_TEST = 'def test_panel():\n    pass\n';
const RENDER_BENCHMARK = 'def test_render(benchmark):\n    pass\n';

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (platforms?: readonly string[]) => `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n${platforms === undefined ? '' : `platforms = ${Formatter.formatJson(platforms)}\n`}`;
const pyproject = (name: string) => `[project]\nname = "${name}"\nversion = "1.2.3"\nrequires-python = "==3.13.*"\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('extension projects', () => {
    it.for([
        { case: 'the platforms its lock requires over the ones its manifest lists', required: ["sys_platform == 'darwin' and platform_machine == 'arm64'", "sys_platform == 'linux' and platform_machine == 'x86_64'"], listed: ['windows-x64'], platforms: ['darwin', 'linux'] },
        { case: 'the platforms its manifest lists under a lock requiring none', required: [], listed: ['windows-x64', 'windows-arm64'], platforms: ['win32'] },
        { case: 'no platform when neither names one', required: [], platforms: undefined },
    ])('states $case', async ({ required, listed, platforms }, { workspace }) => {
        workspace.write({ 'environment/pyproject.toml': `[tool.uv]\nrequired-environments = ${Formatter.formatJson(required)}\n\n[tool.uv.workspace]\nmembers = ["../apps/*"]\n`, 'apps/marker/blender_manifest.toml': manifest(listed), 'apps/marker/pyproject.toml': pyproject('marker-tools') });
        execFileSync(...workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, 'environment') }));

        const graph = await workspace.graph(blender);

        expect(graph.nodes['marker-tools']?.data.metadata?.['platforms']).toStrictEqual(platforms);
    });

    it.for([
        { case: 'holds sources alone', root: 'apps/marker', beside: undefined, delivered: DELIVERY },
        { case: 'sits under the tests root', root: 'tests/marker', beside: undefined, delivered: [] },
        { case: 'holds pytest files beside its manifest', root: 'apps/marker', beside: ['test_panel.py', PANEL_TEST], delivered: [] },
        { case: 'holds benchmarks beside its manifest', root: 'apps/marker', beside: ['bench_render.py', RENDER_BENCHMARK], delivered: [] },
    ] as const)('delivers $delivered of an extension that $case', async ({ root, beside, delivered }, { workspace }) => {
        const graph = await workspace.write({ [join(root, 'blender_manifest.toml')]: manifest(), ...(beside !== undefined && { [join(root, beside[0])]: beside[1] }) }).graph(blender);
        const targets = graph.nodes['marker_tools']?.data.targets ?? {};

        expect(targets).toHaveProperty('pack');
        expect(DELIVERY.filter((target) => target in targets)).toStrictEqual(delivered);
    });

    it('refuses a blender_manifest.toml that is no TOML, naming it', async ({ workspace }) => {
        workspace.write({ 'apps/marker/blender_manifest.toml': 'id = "broken\n' });

        await expect(workspace.graph(blender)).rejects.toSatisfy(matchError(/^apps\/marker\/blender_manifest\.toml: undecodable/v));
    });
});

describe('suite projects', () => {
    it('pack the extension a suite mirrors or names before it runs, and open windows for suites marked ui alone', async ({ workspace }) => {
        workspace.write({
            'environment/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../apps/*", "../suites/*", "../support/session", "../tests/apps/*"]\n',
            'apps/marker/blender_manifest.toml': manifest(),
            'apps/marker/pyproject.toml': pyproject('marker-tools'),
            'suites/overlay/pyproject.toml': pyproject('overlay-suite'),
            'suites/overlay/test_overlay.py': PANEL_TEST,
            'suites/overlay/bench_overlay.py': RENDER_BENCHMARK,
            'support/session/pyproject.toml': pyproject('blender-session'),
            'tests/apps/marker/pyproject.toml': pyproject('marker-suite'),
            'tests/apps/marker/test_panel.py': PANEL_TEST,
            'tests/apps/marker/bench_render.py': RENDER_BENCHMARK,
        });
        execFileSync(...workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, 'environment') }));

        const graph = await workspace.graph(blender, { testSupport: 'support/session', suites: { './suites/overlay/': { manifest: 'apps/marker/blender_manifest.toml', ui: true } } });
        const scheduled = (project: string, target: string) => workspace.context({ graph, project, target }).taskGraph?.dependencies[`${project}:${target}`]?.map(Struct.get('id'));
        const configured = (project: string, target: string) => Record.keys(graph.nodes[project]?.data.targets?.[target]?.configurations ?? {});

        expect(
            ['marker-suite', 'overlay-suite'].map((project) => ({
                project,
                edges: graph.dependencies[project]?.map(({ target }) => target),
                tests: scheduled(project, 'test-host'),
                benchmarks: scheduled(project, 'bench'),
                windowed: [configured(project, 'test-host').includes('ui'), configured(project, 'bench').includes('viewport')],
            })),
        ).toStrictEqual([
            { project: 'marker-suite', edges: ['marker-tools'], tests: ['marker-tools:pack'], benchmarks: ['marker-tools:pack'], windowed: [false, false] },
            { project: 'overlay-suite', edges: ['marker-tools'], tests: ['marker-tools:pack'], benchmarks: ['marker-tools:pack'], windowed: [true, true] },
        ]);
    });
});
