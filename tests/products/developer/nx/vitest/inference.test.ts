import { execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { env, execPath } from 'node:process';
import { createNodes } from '@rasm/nx-vitest';
import { createNodes as workspaceNodes } from '@rasm/nx-vitest/workspace';
import { refused } from '@rasm/testing/errors';
import { taskGraph } from '@rasm/testing/nx';
import { applyDaemonEnvFromClient } from 'nx/src/daemon/client/daemon-environment';
import { describe, expect, vi } from 'vitest';
import { it } from '#/installed';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"repo","workspaces":["libs/*","packages/*"]}' };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('projects a Vitest configuration infers', () => {
    it.for([
        { case: 'a workspace package', files: { 'libs/a/package.json': '{"name":"a"}', 'libs/a/vitest.config.ts': 'export default {};\n' }, config: 'libs/a/vitest.config.ts' },
        { case: 'a project.json', files: { 'tools/a/project.json': '{"name":"a"}', 'tools/a/vitest.config.ts': 'export default {};\n' }, config: 'tools/a/vitest.config.ts' },
        { case: 'a Vite config stating test', files: { 'libs/a/package.json': '{"name":"a"}', 'libs/a/vite.config.ts': 'export default { test: {} };\n' }, config: 'libs/a/vite.config.ts' },
        {
            case: 'a Vitest config beside a Vite config it takes priority over',
            files: { 'libs/a/package.json': '{"name":"a"}', 'libs/a/vite.config.ts': "import 'absent-vite-plugin';\n\nexport default { test: {} };\n", 'libs/a/vitest.config.ts': 'export default {};\n' },
            config: 'libs/a/vitest.config.ts',
        },
    ])('runs vitest over the config of $case', async ({ files, config }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, ...files }).graph({ createNodes });

        expect(graph.nodes['a']?.data.targets?.['test--vitest']?.options).toStrictEqual({ config, projects: [] });
    });

    it.for([
        { case: 'a package.json the workspaces leave out', files: { 'outside/a/package.json': '{"name":"a"}', 'outside/a/vitest.config.ts': 'export default {};\n' } },
        { case: 'a Vite config stating no test', files: { 'libs/a/package.json': '{"name":"a"}', 'libs/a/vite.config.ts': 'export default {};\n' } },
    ])('infers no test target beside $case', async ({ files }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, ...files }).graph({ createNodes });

        expect(Object.values(graph.nodes).filter(({ data }) => 'test--vitest' in { ...data.targets })).toStrictEqual([]);
    });
});

describe('files Nx hands the plugin', () => {
    const WORKSPACE = {
        ...ROOT,
        'vitest.config.ts': "export default { test: { projects: [{ test: { name: 'b', root: 'libs/b' } }] } };\n",
        'libs/b/package.json': '{"name":"b"}',
        'libs/c/package.json': '{"name":"c"}',
        'libs/c/vite.config.ts': 'export default { test: {} };\n',
    };

    it('infers the same targets and inputs for a root Vitest config and local Vite configs with either entry', async ({ workspace }) => {
        workspace.write(WORKSPACE);
        const inferred = async (entry: typeof createNodes) => {
            const { nodes } = await workspace.graph({ createNodes: entry });
            return Object.values(nodes).map(({ name, data: { root, tags, targets } }) => ({ name, root, tags, targets }));
        };

        const project = await inferred(createNodes);
        const rooted = await inferred(workspaceNodes);

        expect(
            project
                .filter(({ targets = {} }) => 'test--vitest' in targets)
                .map(({ name }) => name)
                .toSorted(),
        ).toStrictEqual(['b', 'c']);
        expect(rooted).toStrictEqual(project);
    });

    it('honors literal config include and exclude paths across registrations of the default entry', ({ workspace }) => {
        workspace.install(import.meta.resolve('nx/package.json'), import.meta.resolve('@rasm/nx-vitest/package.json'));
        workspace.write({
            ...ROOT,
            'nx.json': JSON.stringify({
                plugins: [
                    { plugin: '@rasm/nx-vitest', include: ['libs/a/vitest.config.ts'] },
                    { plugin: '@rasm/nx-vitest', include: ['libs/**'], exclude: ['libs/a/vitest.config.ts', 'libs/c/vitest.config.ts'] },
                ],
            }),
            'libs/a/package.json': '{"name":"a"}',
            'libs/a/vitest.config.ts': 'export default {};\n',
            'libs/b/package.json': '{"name":"b"}',
            'libs/b/vitest.config.ts': 'export default {};\n',
            'libs/c/package.json': '{"name":"c"}',
            'libs/c/vitest.config.ts': 'export default {};\n',
        });

        const reported = execFileSync(...workspace.spawned(execPath, [join(workspace.root, 'node_modules/.bin/nx'), 'show', 'projects', '--withTarget=test--vitest', '--json'], { encoding: 'utf-8' }, { NX_ISOLATE_PLUGINS: 'false' }));

        const projects: unknown = JSON.parse(reported);
        expect(projects).toStrictEqual(expect.arrayContaining(['a', 'b']));
        expect(projects).toHaveLength(2);
    });
});

describe('a root configuration listing projects', () => {
    it.for([
        { case: 'project glob matches no folder', config: "export default { test: { projects: ['packages/*'] } };\n", refusal: /^vitest\.config\.ts unloaded tool: vitest/u },
        { case: 'inline project roots in a folder no project holds', config: "export default { test: { projects: [{ test: { name: 'suite', root: 'tools/suite' } }] } };\n", refusal: /^vitest\.config\.ts declares a project under tools\/suite, which no project root holds$/u },
    ])('refuses a root configuration whose $case', async ({ config, refusal }, { workspace }) => {
        await expect(workspace.write({ ...ROOT, 'vitest.config.ts': config, 'tools/suite/a.test.ts': '' }).graph({ createNodes })).rejects.toSatisfy(refused(refusal));
    });
});

describe('browser suites', () => {
    it('declares on each suite only its own projects screenshot folder, and no suite the html report the whole run writes', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a"}',
                'libs/b/package.json': '{"name":"b"}',
                'vitest.config.ts': `import { playwright } from '@vitest/browser-playwright';\n\nexport default { test: { reporters: [['html', { outputFile: 'report/index.html' }]], projects: [${['a', 'b'].map((name) => `{ test: { name: '${name}', root: 'libs/${name}', browser: { enabled: true, provider: playwright(), instances: [{ browser: 'chromium' }], screenshotDirectory: 'shots/${name}' } } }`).join(', ')}] } };\n`,
            })
            .graph({ createNodes });
        const declared = (name: string) => graph.nodes[name]?.data.targets?.['test--vitest']?.outputs?.filter((output) => output.includes('shots') || output.includes('report'));

        expect([declared('a'), declared('b')]).toStrictEqual([['{projectRoot}/shots/a'], ['{projectRoot}/shots/b']]);
    });

    it.for([
        { case: 'enables a browser provider', config: "import { playwright } from '@vitest/browser-playwright';\n\nexport default { test: { browser: { enabled: true, provider: playwright(), instances: [{ browser: 'chromium' }] } } };\n", hosts: ['host:browser'] },
        { case: 'names a browser provider it leaves disabled', config: "import { playwright } from '@vitest/browser-playwright';\n\nexport default { test: { browser: { enabled: false, provider: playwright(), instances: [{ browser: 'chromium' }] } } };\n", hosts: [] },
        { case: 'runs on node alone', config: 'export default {};\n', hosts: [] },
    ])('tags the host a package needs where its Vitest config $case', async ({ config, hosts }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/ui/package.json': '{"name":"ui"}', 'libs/ui/vitest.config.ts': config }).graph({ createNodes });

        expect(graph.nodes['ui']?.data.targets?.['test--vitest']).toBeDefined();
        expect((graph.nodes['ui']?.data.tags ?? []).filter((tag) => tag.startsWith('host:'))).toStrictEqual(hosts);
    });
});

describe('task order', () => {
    it('runs the codegen targets of the project before test--vitest', async ({ workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","nx":{"targets":{"codegen--schema":{"command":"echo"}}}}', 'libs/a/vitest.config.ts': 'export default {};\n' }).graph({ createNodes });

        const tasks = taskGraph(graph, ['a'], ['test--vitest']);

        expect(tasks.dependencies['a:test--vitest']).toStrictEqual([{ id: 'a:codegen--schema' }]);
    });
});

describe('test mode', () => {
    it('recomputes the suite when another Nx client changes NODE_ENV during resolution', async ({ workspace, onTestFinished }) => {
        const previous = { ...env };
        onTestFinished(() => {
            applyDaemonEnvFromClient(previous);
        });
        await using server = createServer((_request, response) => {
            applyDaemonEnvFromClient({ ...previous, NODE_ENV: 'test' });
            response.end();
        });
        await once(server.listen(0, '127.0.0.1'), 'listening');
        const address = server.address();
        if (address === null || typeof address === 'string') {
            throw new Error('The configuration fixture did not start an HTTP server');
        }
        workspace.write({
            ...ROOT,
            'libs/a/package.json': '{"name":"a"}',
            'libs/b/package.json': '{"name":"b"}',
            'vitest.config.ts': `export default async () => {
    const project = process.env.NODE_ENV === 'production' ? 'libs/a' : 'libs/b';
    if (project === 'libs/a') await fetch('http://127.0.0.1:${address.port}');
    return { test: { projects: [project] } };
};\n`,
        });
        applyDaemonEnvFromClient({ ...previous, NODE_ENV: 'production' });

        const production = await workspace.graph({ createNodes });
        const test = await workspace.graph({ createNodes });

        expect([production.nodes['a']?.data.targets?.['test--vitest']?.options, test.nodes['b']?.data.targets?.['test--vitest']?.options]).toStrictEqual([
            { config: 'vitest.config.ts', projects: [] },
            { config: 'vitest.config.ts', projects: [] },
        ]);
    });

    it('infers the projects selected by NODE_ENV again after it changes', async ({ workspace, onTestFinished }) => {
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        workspace.write({
            ...ROOT,
            'libs/a/package.json': '{"name":"a"}',
            'libs/b/package.json': '{"name":"b"}',
            'vitest.config.ts': "export default { test: { projects: [process.env.NODE_ENV === 'production' ? 'libs/a' : 'libs/b'] } };\n",
        });

        vi.stubEnv('NODE_ENV', 'production');
        const production = await workspace.graph({ createNodes });
        vi.stubEnv('NODE_ENV', 'test');
        const test = await workspace.graph({ createNodes });

        const owners = ({ nodes }: typeof test) => Object.values(nodes).flatMap(({ name, data }) => (data.targets?.['test--vitest'] === undefined ? [] : [name]));
        expect([owners(production), owners(test)]).toStrictEqual([['a'], ['b']]);
    });

    it.for([
        { case: 'keeping a stated NODE_ENV', stated: 'production', seen: ['true', 'true', 'production'] },
        { case: 'setting NODE_ENV test where none is stated', stated: undefined, seen: ['true', 'true', 'test'] },
    ])('loads the configuration under the TEST, VITEST, and NODE_ENV values vitest sets, $case, and restores the process environment after', async ({ stated, seen }, { workspace, onTestFinished }) => {
        vi.stubEnv('TEST', undefined);
        vi.stubEnv('VITEST', 'outer');
        vi.stubEnv('NODE_ENV', stated);
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a"}', 'libs/a/vitest.config.ts': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(new URL('seen.json', import.meta.url), JSON.stringify([process.env.TEST, process.env.VITEST, process.env.NODE_ENV]));\n\nexport default {};\n" });

        await workspace.graph({ createNodes });

        expect([JSON.parse(readFileSync(join(workspace.root, 'libs/a/seen.json'), 'utf-8')), [env['TEST'], env['VITEST'], env['NODE_ENV']]]).toStrictEqual([seen, [undefined, 'outer', stated]]);
    });
});
