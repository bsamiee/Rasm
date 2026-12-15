import { globSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { Mod } from '@rasm/claude-harness/plugin/mod';
import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { chromeExtension } from '@rasm/web-extension/vite.node';
import { Array, Effect, FileSystem, Function, Option, Predicate, Record, Result, Schema } from 'effect';
import { Yaml } from 'effect/encoding';
import type { KnipConfiguration } from 'knip';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILTIN_IGNORED = new Set(['@types/node', 'knip', 'typescript']);
const COLLECTION = /^(?<collection>[^:]+):/u;
const PRUNED_DIRS = new Set(['node_modules', '.git', '.cache', '.artifacts', '.nx', '.venv', 'assets', 'dist', 'target', '.build', '.tmp', 'DerivedData', 'TestResults']);

// --- [MODELS] --------------------------------------------------------------------------

const NxConfig = Schema.fromJsonString(
    Schema.Struct({
        conformance: Schema.optionalKey(Schema.Struct({ rules: Schema.Array(Schema.Struct({ rule: Schema.String })) })),
        plugins: Schema.Array(
            Schema.Union([
                Schema.String,
                Schema.Struct({
                    plugin: Schema.String,
                    options: Schema.optionalKey(
                        Schema.Struct({
                            compiler: Schema.optionalKey(Schema.String),
                            oxlintConfig: Schema.optionalKey(Schema.String),
                            stylelintConfig: Schema.optionalKey(Schema.String),
                        }),
                    ),
                }),
            ]),
        ),
        sync: Schema.optionalKey(Schema.Struct({ globalGenerators: Schema.String.pipe(Schema.Array, Schema.optionalKey) })),
        targetDefaults: Schema.optionalKey(
            Schema.Record(
                Schema.String,
                Schema.Struct({ executor: Schema.optionalKey(Schema.String) }).pipe((row) => Schema.Union([row, Schema.Array(row)])),
            ),
        ),
    }),
);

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

const PnpmWorkspace = Schema.Struct({ pnpmfile: Schema.optionalKey(Schema.String) });

const decodeNxConfig = Schema.decodeEffect(NxConfig);
const decodePnpmWorkspace = Schema.decodeUnknownEffect(PnpmWorkspace);
const decodePackageManifest = Schema.decodeEffect(PackageManifest);

// --- [COMPOSITION] ---------------------------------------------------------------------

const knip = () =>
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const top = dirname(import.meta.dirname);
        const suffixes = {
            manifests: Mod.manifest,
            packages: 'package.json',
            hostings: 'hosting.config.ts',
            tsconfigs: 'tsconfig.json',
            vitestConfigs: 'vitest.config.ts',
            corpora: 'fixtures/README.md',
        } as const;
        const [nxConfig, { pnpmfile }] = yield* Effect.all(
            [
                fs.readFileString(join(top, 'nx.json')).pipe(Effect.flatMap(decodeNxConfig)),
                fs.readFileString(join(top, 'pnpm-workspace.yaml')).pipe(
                    Effect.flatMap((text) => Effect.fromResult(Yaml.parse(text))),
                    Effect.flatMap(decodePnpmWorkspace),
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const tracked = globSync(
            Record.values(suffixes).map((file) => `**/${file}`),
            { cwd: top, exclude: (path) => PRUNED_DIRS.has(path.slice(path.lastIndexOf('/') + 1)) },
        );
        const { manifests, packages, hostings, tsconfigs, vitestConfigs, corpora } = Record.map(suffixes, (suffix) => tracked.filter((file) => file === suffix || file.endsWith(`/${suffix}`)));
        const nxPlugins = new Set(nxConfig.plugins.map((entry) => (Predicate.isString(entry) ? entry : entry.plugin)));
        const collections = Array.dedupe([...Record.values(nxConfig.targetDefaults ?? {}).flatMap((rows) => Array.ensure(rows).flatMap(({ executor }) => Array.fromNullishOr(executor))), ...(nxConfig.sync?.globalGenerators ?? [])].flatMap((id) => Array.fromNullishOr(COLLECTION.exec(id)?.groups?.['collection']))).filter(
            (name) => !nxPlugins.has(name),
        );
        const typescript = Array.findFirst(nxConfig.plugins, (entry) => (Predicate.isObject(entry) && entry.plugin === '@rasm/nx-typescript' ? Option.fromUndefinedOr(entry.options) : Option.none()));
        const roots = new Set(packages.map(dirname));
        const tsconfigRoots = new Set(tsconfigs.map(dirname));
        const benchmarkInputs = Record.fromEntries(
            corpora
                .map(dirname)
                .filter((at) => roots.has(dirname(at)))
                .map((at) => [dirname(at), { project: Array.make('**/*!', `!${relative(dirname(at), at)}/**`) }] as const),
        );
        const plugins = manifests.map((manifest) => join(manifest, relative(Mod.manifest, '.'))).filter((root) => roots.has(root));
        const entries = yield* Effect.forEach(
            plugins,
            (root) =>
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
            { concurrency: 'unbounded' },
        );
        const extensions = yield* Effect.filterMapEffect(roots, (root) => chromeExtension.entries(join(top, root)).pipe(Effect.map((sources) => Result.fromOption(sources, Function.constVoid).pipe(Result.map((found) => [root, { entry: found.map((source) => relative(join(top, root), source)) }] as const)))), {
            concurrency: 'unbounded',
        });
        const conformance = Record.toEntries(
            Array.groupBy(
                (nxConfig.conformance?.rules ?? []).flatMap(({ rule }) => Array.fromNullishOr(findPackageJSON(pathToFileURL(join(top, rule)))).map((manifest) => ({ root: relative(top, dirname(manifest)), entry: relative(dirname(manifest), join(top, rule)) }))),
                ({ root }) => root,
            ),
        ).map(([root, rules]): readonly [string, { readonly entry: string[] }] => [root, { entry: rules.map(({ entry }) => entry) }]);
        const webApps = hostings
            .map(dirname)
            .filter((root) => roots.has(root))
            .map((root): readonly [string, { readonly entry: string[] }] => [root, { entry: ['server/main.ts'] }]);
        const targetIgnores = yield* Effect.filterMapEffect(
            packages.filter((pkg) => !tsconfigRoots.has(dirname(pkg))),
            (pkg) =>
                fs.readFileString(join(top, pkg)).pipe(
                    Effect.flatMap(decodePackageManifest),
                    Effect.map((manifest) => Array.dedupe(Record.values(manifest.nx?.targets ?? {}).flatMap((target) => (target.inputs ?? []).flatMap((input) => (Predicate.isObject(input) ? (input.externalDependencies ?? []) : [])))).filter((dep) => !BUILTIN_IGNORED.has(dep))),
                    Effect.map((deps) => (Array.isReadonlyArrayNonEmpty(deps) ? Result.succeed([dirname(pkg), { ignoreDependencies: deps }] as const) : Result.failVoid)),
                ),
            { concurrency: 'unbounded' },
        );
        const optionOf = (key: 'compiler' | 'oxlintConfig' | 'stylelintConfig') =>
            typescript.pipe(
                Option.flatMap((options) => Option.fromUndefinedOr(options[key])),
                Option.toArray,
            );
        return {
            include: ['files', 'subpaths', 'dependencies', 'unlisted', 'binaries', 'unresolved', 'exports', 'types', 'enumMembers', 'namespaceMembers', 'duplicates', 'catalogReferences', 'cycles'],
            treatConfigHintsAsErrors: true,
            treatTagHintsAsErrors: true,
            ignoreBinaries: ['ast-grep', 'clang-tidy', 'uv'],
            ignoreDependencies: ['@effect/language-service', 'adobe', Mod.module],
            cycles: { dynamicImports: true },
            rules: { cycles: 'error' },
            oxlint: { config: optionOf('oxlintConfig') },
            ...(pnpmfile !== undefined && { pnpm: { entry: [pnpmfile] } }),
            stylelint: { config: optionOf('stylelintConfig') },
            compilers: {
                css: (text: string) =>
                    [...text.replaceAll(/\/\*[\s\S]*?\*\//gu, '').matchAll(/@import\s+(?:url\(\s*)?(?:['"](?<imp>[^'"]+)['"]|(?<impBare>[^'"\s)]+))\s*\)?|url\(\s*['"]?(?<asset>(?:@[^/'")\s]+\/|(?!data:|https?:|[./#])[^'"/)\s.:]+\/)[^'")\s]+)['"]?\s*\)/gu)]
                        .flatMap(({ groups }) => Array.fromNullishOr(groups?.['imp'] ?? groups?.['impBare'] ?? groups?.['asset']))
                        .map((specifier) => `import '${specifier}';`)
                        .join('\n'),
            },
            ignoreIssues: {
                'products/apps/chrome/{mezrab,varaq}/package.json': ['subpaths'],
            },
            wrangler: { entry: ['cloudflare.config.ts', '**/*.worker.ts', '**/*.entry.ts'] },
            workspaces: Record.union(
                {
                    '.': { entry: vitestConfigs.filter((file) => !roots.has(dirname(file))), project: [], ignoreDependencies: ['@rasm/extendscript', 'oxfmt', ...optionOf('compiler'), ...collections, ...(nxConfig.conformance === undefined ? [] : ['@nx/conformance'])] },
                    'products/apps/adobe/atelier/server': { ignoreDependencies: ['@adobe/cc-ext-uxp-types', 'es5-shim'] },
                    'tests/support/typescript/bench': { entry: ['provider.config.ts', 'browser-provider.ts'] },
                },
                Record.union(Record.fromEntries([...entries, ...extensions, ...webApps, ...conformance, ...targetIgnores]), benchmarkInputs, (discovered, project) => ({ ...discovered, ...project })),
                (stated, derived) => ({ ...stated, ...derived }),
            ),
        } satisfies KnipConfiguration;
    }).pipe(Effect.provide(layer), Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export default knip;
