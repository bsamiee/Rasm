import { dirname, join, relative } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Mod } from '@rasm/claude-harness/plugin/mod';
import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { Effect, FileSystem, Record } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import type { KnipConfiguration } from 'knip';

// --- [KNIP] ----------------------------------------------------------------------------

const knip = () =>
    Effect.gen(function* () {
        const [fs, spawner] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner]);
        const top = dirname(import.meta.dirname);
        const manifests = yield* spawner.lines(ChildProcess.make('git', ['ls-files', '--', `:(glob)**/${Mod.manifest}`], { cwd: top }));
        const plugins = yield* Effect.filter(
            manifests.map((manifest) => join(manifest, relative(Mod.manifest, '.'))),
            (root) => fs.exists(join(top, root, 'package.json')),
        );
        const entries = yield* Effect.forEach(plugins, (root) =>
            Effect.gen(function* () {
                const modules = yield* claudeCodePlugin.modules(join(top, root)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Record.empty<string, string>())));
                const files = yield* claudeCodePlugin.files(join(top, root));
                return [root, { entry: [...Record.values(modules).map((module) => relative(join(top, root), module)), ...files] }] as const;
            }),
        );
        return {
            exclude: ['catalog'],
            treatConfigHintsAsErrors: true,
            treatTagHintsAsErrors: true,
            ignoreBinaries: ['ast-grep', 'icu4x-datagen', 'jq', 'make', 'rg', 'shasum', 'uv'],
            ignoreDependencies: ['@effect/language-service', 'adobe', Mod.module, 'indesign-uxp-types'],
            cycles: { dynamicImports: true },
            rules: { cycles: 'error' },
            oxlint: { config: ['.config/oxlintrc.json'] },
            ignoreIssues: {
                'package.json': ['dependencies', 'devDependencies', 'optionalPeerDependencies'],
                'products/apps/chrome/*/package.json': ['subpaths'],
            },
            wrangler: { entry: ['cloudflare.config.ts'] },
            workspaces: {
                '.': { entry: [], project: [] },
                'libs/typescript/graphics/harfbuzz': { ignoreDependencies: ['@types/emscripten'] },
                'products/apps/adobe/atelier/server': { ignoreDependencies: ['es5-shim'] },
                'products/apps/chrome/varaq': { ignoreDependencies: ['@material-symbols/svg-400'] },
                'products/web/*': { entry: ['server/main.ts'] },
                'tests/libs/typescript/data/database': { entry: ['do.worker.ts'] },
                ...Record.fromEntries(entries),
            },
        } satisfies KnipConfiguration;
    }).pipe(Effect.provide(layer), Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export default knip;
