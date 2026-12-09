import plugin from '@rasm/nx-vite';
import { clean } from '@rasm/nx/executors/clean/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIB = "lib: { entry: 'index.ts', name: 'lib' }";

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    workspace.install(import.meta.resolve('vite/package.json'));
    workspace.write({ 'package.json': '{"name":"repo","type":"module","workspaces":["apps/*"]}', 'package-lock.json': '{}' });
});

describe('projects the Vite targets join', () => {
    it('infers a project only where a project.json or a package.json the workspaces list sits beside the config', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/listed/package.json': '{"name":"listed","type":"module"}',
                'apps/listed/vite.config.ts': `export default { build: { ${LIB} } };\n`,
                'tools/marked/project.json': '{"name":"marked"}',
                'tools/marked/vite.config.mts': `export default { build: { ${LIB} } };\n`,
                'tools/unlisted/package.json': '{"name":"unlisted"}',
                'tools/unlisted/vite.config.ts': `export default { build: { ${LIB} } };\n`,
            })
            .graph(plugin);

        expect(Record.mapEntries(graph.nodes, ({ data }) => [data.root, 'build' in (data.targets ?? {})])).toStrictEqual({ 'apps/listed': true, 'tools/marked': true });
    });

    it('infers a previously unlisted config once a project.json appears beside it', async ({ workspace }) => {
        workspace.write({
            'tools/unlisted/package.json': '{"name":"unlisted","type":"module"}',
            'tools/unlisted/vite.config.ts': `export default { build: { ${LIB} } };\n`,
        });

        const before = await workspace.graph(plugin);
        const after = await workspace.write({ 'tools/unlisted/project.json': '{"name":"unlisted"}' }).graph(plugin);

        expect({ before: 'unlisted' in before.nodes, after: 'build' in (after.nodes['unlisted']?.data.targets ?? {}) }).toStrictEqual({ before: false, after: true });
    });

    it.for([
        { case: 'entry page', files: { 'apps/web/index.html': '<!doctype html>\n', 'apps/web/vite.config.ts': 'export default {};\n' }, targets: ['build', 'preview', 'serve'], type: 'app' },
        { case: 'nothing to build', files: { 'apps/web/vite.config.ts': 'export default {};\n' }, targets: [], type: 'lib' },
        { case: 'server block and nothing to build', files: { 'apps/web/vite.config.ts': 'export default { server: { port: 4300 } };\n' }, targets: [], type: 'lib' },
        { case: 'rolldown input only', files: { 'apps/web/vite.config.ts': "export default { build: { rolldownOptions: { input: 'index.ts' } } };\n" }, targets: ['build'], type: 'app' },
        { case: 'top-level input only', files: { 'apps/web/vite.config.ts': "export default { input: 'index.ts' };\n" }, targets: ['build'], type: 'app' },
        { case: 'ssr entry only', files: { 'apps/web/vite.config.ts': "export default { build: { ssr: 'index.ts' } };\n" }, targets: ['build'], type: 'app' },
        { case: 'entry page in root folder config states', files: { 'apps/web/src/index.html': '<!doctype html>\n', 'apps/web/vite.config.ts': "export default { root: 'src' };\n" }, targets: ['build', 'preview', 'serve'], type: 'app' },
        { case: 'buildApp builder only', files: { 'apps/web/vite.config.ts': 'export default { builder: { buildApp: async () => {} } };\n' }, targets: ['build'], type: 'app' },
        {
            case: 'rolldown input and ready signal',
            files: { 'apps/web/vite.config.ts': "export default { plugins: [{ name: 'nx-ready-signal' }], build: { rolldownOptions: { input: 'index.ts' } } };\n" },
            targets: ['build', 'preview', 'serve'],
            type: 'app',
        },
        { case: 'library only', files: { 'apps/web/vite.config.ts': `export default { build: { ${LIB} } };\n` }, targets: ['build'], type: 'lib' },
        { case: 'library and entry page', files: { 'apps/web/index.html': '<!doctype html>\n', 'apps/web/vite.config.ts': `export default { build: { ${LIB} } };\n` }, targets: ['build'], type: 'lib' },
        { case: 'library and empty server block', files: { 'apps/web/vite.config.ts': `export default { build: { ${LIB} }, server: {} };\n` }, targets: ['build', 'preview', 'serve'], type: 'lib' },
        { case: 'library and preview block', files: { 'apps/web/vite.config.ts': `export default { build: { ${LIB} }, preview: { port: 4400 } };\n` }, targets: ['build', 'preview', 'serve'], type: 'lib' },
        {
            case: 'library whose config function states server in serve mode only',
            files: { 'apps/web/vite.config.ts': `export default ({ command }) => ({ build: { ${LIB} }, server: command === 'serve' ? { port: 4300 } : undefined });\n` },
            targets: ['build', 'preview', 'serve'],
            type: 'lib',
        },
        {
            case: 'library whose serve-only plugin states server',
            files: { 'apps/web/vite.config.ts': `export default { build: { ${LIB} }, plugins: [{ name: 'serves', apply: 'serve', config: () => ({ server: { port: 4300 } }) }] };\n` },
            targets: ['build', 'preview', 'serve'],
            type: 'lib',
        },
        {
            case: 'library whose config refuses serve mode',
            files: { 'apps/web/vite.config.ts': `export default ({ command }) => {\n    if (command === 'serve') {\n        throw new Error('builds only');\n    }\n    return { build: { ${LIB} } };\n};\n` },
            targets: ['build'],
            type: 'lib',
        },
    ])('infers $targets for config with $case', async ({ files, targets, type }, { workspace }) => {
        const graph = await workspace.write({ 'apps/web/project.json': '{"name":"web"}', ...files }).graph(plugin);
        const { type: inferred, data } = graph.nodes['web'] ?? {};

        expect({
            targets: Record.keys(data?.targets ?? {})
                .filter((name) => /^(?:build|serve|preview)$/u.test(name))
                .toSorted(),
            type: inferred,
            technologies: data?.metadata?.technologies,
            tags: data?.tags ?? [],
        }).toStrictEqual({ targets, type, technologies: ['vite'], tags: [] });
    });

    it.for([
        { case: 'config', source: 'const mode = process.env.NODE_ENV;\n' },
        { case: 'imported module', source: "import { mode } from 'fixture-environment';\n" },
    ])('infers a library server under Vite default NODE_ENV when $case reads it', async ({ source }, { workspace }) => {
        vi.stubEnv('NODE_ENV', undefined);
        const graph = await workspace
            .write({
                'apps/web/package.json': '{"name":"web","type":"module"}',
                'apps/web/vite.config.ts': `${source}\nexport default { build: { ${LIB} }, server: mode === 'development' ? { port: 4312 } : undefined };\n`,
                'node_modules/fixture-environment/package.json': '{"name":"fixture-environment","type":"module","exports":"./index.js"}',
                'node_modules/fixture-environment/index.js': 'export const mode = process.env.NODE_ENV;\n',
            })
            .graph(plugin);

        expect(graph.nodes['web']?.data.targets?.['serve']).toBeDefined();
    });

    it('builds the project and the build of each project it depends on before preview serves the build', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/web/project.json': '{"name":"web","implicitDependencies":["ui"],"targets":{"codegen":{"executor":"nx:noop"}}}',
                'apps/web/index.html': '<!doctype html>\n',
                'apps/web/vite.config.ts': 'export default {};\n',
                'libs/ui/project.json': '{"name":"ui"}',
                'libs/ui/vite.config.ts': `export default { build: { ${LIB} } };\n`,
            })
            .graph(plugin);

        const { dependencies, continuousDependencies } = Workspace.taskGraph({ graph, projects: ['web'], targets: ['preview'] });

        expect([dependencies['web:preview']?.map(({ id }) => id).toSorted(), continuousDependencies['web:preview'], dependencies['web:build']?.map(({ id }) => id).toSorted()]).toStrictEqual([['web:build', 'web:codegen'], [], ['ui:build', 'web:codegen']]);
    });

    it('removes with clean every file vite build wrote, and nothing else', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/web/package.json': '{"name":"web","type":"module"}',
                'apps/web/index.ts': 'export const value = 1;\n',
                'apps/web/vite.config.ts': `export default { build: { ${LIB} }, plugins: [{ name: 'routes', configEnvironment: () => ({ build: { outDir: '.output/client' } }) }] };\n`,
            })
            .graph(plugin);
        const before = workspace.files('node_modules', 'tmp');
        await workspace.run({ graph, project: 'web', target: 'build' });
        const built = workspace.files('node_modules', 'tmp').difference(before);
        await workspace.execute(clean, { graph, project: 'web', target: 'clean' });

        expect({ built: built.size > 0, left: [...workspace.files('node_modules', 'tmp').symmetricDifference(before)] }).toStrictEqual({ built: true, left: [] });
    });

    it('honors optional *TargetName overrides and wires preview and dependency builds to buildTargetName', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/web/project.json': '{"name":"web"}',
                'apps/web/index.html': '<!doctype html>\n',
                'apps/web/vite.config.ts': 'export default {};\n',
            })
            .graph(plugin, { buildTargetName: 'bundle', serveTargetName: 'dev', previewTargetName: 'view', cleanTargetName: 'purge' });
        const targets = graph.nodes['web']?.data.targets ?? {};

        expect({
            names: Record.keys(targets).toSorted(),
            bundleDependsOn: targets['bundle']?.dependsOn,
            viewDependsOn: targets['view']?.dependsOn,
        }).toStrictEqual({
            names: ['bundle', 'dev', 'purge', 'view'],
            bundleDependsOn: ['codegen{,--*}', '^codegen{,--*}', '^bundle{,--*}'],
            viewDependsOn: ['codegen{,--*}', '^codegen{,--*}', 'bundle'],
        });
    });

    it('emits build--vite when the project also holds an emitting tsconfig.json, and plain build when noEmit is set', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/hybrid/project.json': '{"name":"hybrid"}',
                'apps/hybrid/index.html': '<!doctype html>\n',
                'apps/hybrid/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"outDir":"dist"}}',
                'apps/hybrid/vite.config.ts': 'export default {};\n',
                'apps/checked/project.json': '{"name":"checked"}',
                'apps/checked/index.html': '<!doctype html>\n',
                'apps/checked/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
                'apps/checked/vite.config.ts': 'export default {};\n',
            })
            .graph(plugin);

        expect({
            hybridTargets: Record.keys(graph.nodes['hybrid']?.data.targets ?? {}).toSorted(),
            hybridPreviewDependsOn: graph.nodes['hybrid']?.data.targets?.['preview']?.dependsOn,
            checkedTargets: Record.keys(graph.nodes['checked']?.data.targets ?? {}).toSorted(),
        }).toStrictEqual({
            hybridTargets: ['build', 'build--vite', 'clean', 'preview', 'serve'],
            hybridPreviewDependsOn: ['codegen{,--*}', '^codegen{,--*}', 'build--vite'],
            checkedTargets: ['build', 'clean', 'preview', 'serve'],
        });
    });
});
