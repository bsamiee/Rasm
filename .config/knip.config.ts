import { dirname, join, relative } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Mod } from '@rasm/claude-harness/plugin/mod';
import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { run } from '@rasm/process/child/run';
import { chromeExtension } from '@rasm/web-extension/vite.node';
import { Array, Effect, FileSystem, Option, Predicate, Record, Result, Schema, String } from 'effect';
import type { KnipConfiguration } from 'knip';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILTIN_IGNORED = new Set(['@types/node', 'knip', 'typescript']);

// --- [MODELS] --------------------------------------------------------------------------

const PackageManifest = Schema.fromJsonString(
    Schema.Struct({
        nx: Schema.optionalKey(
            Schema.Struct({
                targets: Schema.optionalKey(
                    Schema.Record(
                        Schema.String,
                        Schema.Struct({
                            inputs: Schema.Union([Schema.String, Schema.Struct({ externalDependencies: Schema.String.pipe(Schema.Array, Schema.optionalKey) })]).pipe(Schema.Array, Schema.optionalKey),
                        }),
                    ),
                ),
            }),
        ),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const knip = () =>
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const top = dirname(import.meta.dirname);
        const tracked = (file: string) => run(['git', 'ls-files', '-z', '--', `:(glob)**/${file}`], { cwd: top }).pipe(Effect.map(({ stdout }) => stdout.split('\0').filter(String.isNonEmpty)));
        const [manifests, packages, hostings, tsconfigs] = yield* Effect.all([tracked(Mod.manifest), tracked('package.json'), tracked('hosting.config.ts'), tracked('tsconfig.json')], { concurrency: 'unbounded' });
        const roots = new Set(packages.map(dirname));
        const tsconfigRoots = new Set(tsconfigs.map(dirname));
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
        const webApps = hostings
            .map(dirname)
            .filter((root) => roots.has(root))
            .map((root): readonly [string, { readonly entry: string[] }] => [root, { entry: ['server/main.ts'] }]);
        const targetIgnores = yield* Effect.filterMapEffect(
            packages.filter((pkg) => !tsconfigRoots.has(dirname(pkg))),
            (pkg) =>
                fs.readFileString(join(top, pkg)).pipe(
                    Effect.flatMap(Schema.decodeEffect(PackageManifest)),
                    Effect.map((manifest) => Array.dedupe(Record.values(manifest.nx?.targets ?? {}).flatMap((target) => (target.inputs ?? []).flatMap((input) => (Predicate.isObject(input) ? (input.externalDependencies ?? []) : [])))).filter((dep) => !BUILTIN_IGNORED.has(dep))),
                    Effect.map((deps) => (Array.isReadonlyArrayNonEmpty(deps) ? Result.succeed([dirname(pkg), { ignoreDependencies: deps }] as const) : Result.failVoid)),
                ),
            { concurrency: 'unbounded' },
        );
        return {
            exclude: ['catalog'],
            treatConfigHintsAsErrors: true,
            treatTagHintsAsErrors: true,
            ignoreBinaries: ['uv'],
            ignoreDependencies: ['@effect/language-service', 'adobe', Mod.module],
            cycles: { dynamicImports: true },
            rules: { cycles: 'error' },
            oxlint: { config: ['.config/oxlint.config.ts'] },
            compilers: {
                css: (text: string) => [...text.matchAll(/@import\s+['"](?<imp>[^'"]+)['"]|url\(['"]?(?<asset>@[^'")]+)['"]?\)/gu)].map(({ groups }) => `import '${groups?.['imp'] ?? groups?.['asset']}';`).join('\n'),
            },
            ignoreIssues: {
                'package.json': ['dependencies', 'devDependencies', 'optionalPeerDependencies'],
                'products/apps/chrome/{mezrab,varaq}/package.json': ['subpaths'],
            },
            wrangler: { entry: ['cloudflare.config.ts', '**/*.worker.ts', '**/*.entry.ts'] },
            workspaces: Record.union(
                {
                    '.': { entry: [], project: [] },
                    'products/apps/adobe/atelier/server': { ignoreDependencies: ['@adobe/premierepro', 'es5-shim'] },
                },
                Record.fromEntries([...entries, ...extensions, ...webApps, ...targetIgnores]),
                (stated, derived) => ({ ...stated, ...derived }),
            ),
        } satisfies KnipConfiguration;
    }).pipe(Effect.provide(layer), Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export default knip;
