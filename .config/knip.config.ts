import { dirname, join, relative } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Mod } from '@rasm/claude-harness/plugin/mod';
import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { run } from '@rasm/process/child/run';
import { chromeExtension } from '@rasm/web-extension/vite.node';
import { Effect, Option, Record, Result, String } from 'effect';
import type { KnipConfiguration } from 'knip';

// --- [KNIP] ----------------------------------------------------------------------------

const knip = () =>
    Effect.gen(function* () {
        const top = dirname(import.meta.dirname);
        const tracked = (file: string) => run(['git', 'ls-files', '-z', '--', `:(glob)**/${file}`], { cwd: top }).pipe(Effect.map(({ stdout }) => stdout.split('\0').filter(String.isNonEmpty)));
        const [manifests, packages] = yield* Effect.all([tracked(Mod.manifest), tracked('package.json')], { concurrency: 'unbounded' });
        const roots = new Set(packages.map(dirname));
        const plugins = manifests.map((manifest) => join(manifest, relative(Mod.manifest, '.'))).filter((root) => roots.has(root));
        const entries = yield* Effect.forEach(plugins, (root) =>
            Effect.gen(function* () {
                const modules = yield* claudeCodePlugin.modules(join(top, root)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Record.empty<string, string>())));
                const files = yield* claudeCodePlugin.files(join(top, root));
                return [
                    root,
                    {
                        entry: Record.values(modules)
                            .map((module) => relative(join(top, root), module))
                            .concat(files),
                    },
                ] as const;
            }),
        );
        const extensions = yield* Effect.filterMapEffect(
            roots,
            (root) => chromeExtension.entries(join(top, root)).pipe(Effect.map((sources) => Option.match(sources, { onNone: () => Result.failVoid, onSome: (found) => Result.succeed([root, { entry: found.map((source) => relative(join(top, root), source)) }] as const) }))),
            { concurrency: 'unbounded' },
        );
        return {
            exclude: ['catalog'],
            treatConfigHintsAsErrors: true,
            treatTagHintsAsErrors: true,
            ignoreBinaries: ['ast-grep', 'icu4x-datagen', 'jq', 'make', 'rg', 'shasum', 'swift', 'uv'],
            ignoreDependencies: ['@effect/language-service', 'adobe', Mod.module, 'indesign-uxp-types'],
            cycles: { dynamicImports: true },
            rules: { cycles: 'error' },
            oxlint: { config: ['.config/oxlint.config.ts'] },
            ignoreIssues: {
                'package.json': ['dependencies', 'devDependencies', 'optionalPeerDependencies'],
                'products/apps/chrome/*/package.json': ['subpaths'],
            },
            wrangler: { entry: ['cloudflare.config.ts'] },
            workspaces: Record.union(
                {
                    '.': { entry: [], project: [] },
                    'libs/typescript/typography/harfbuzz': { ignoreDependencies: ['@types/emscripten'] },
                    'products/apps/adobe/atelier/server': { ignoreDependencies: ['es5-shim'] },
                    'products/apps/chrome/varaq': { ignoreDependencies: ['@material-symbols/svg-400'] },
                    'products/web/*': { entry: ['server/main.ts'] },
                    'tests/libs/typescript/data/database': { entry: ['do.worker.ts'] },
                },
                Record.fromEntries([...entries, ...extensions]),
                (stated, derived) => ({ ...stated, ...derived }),
            ),
        } satisfies KnipConfiguration;
    }).pipe(Effect.provide(layer), Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export default knip;
