import { globSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { readCachedProjectGraph } from '@nx/devkit';
import { Mod } from '@rasm/claude-harness/plugin/mod';
import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { NxWorkspace } from '@rasm/nx/workspace';
import { chromeExtension } from '@rasm/web-extension/vite.node';
import { Array, Cause, Effect, FileSystem, Function, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import type { KnipConfiguration, WorkspaceProjectConfig } from 'knip';
import { defineConfig } from 'knip/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILTIN_IGNORED = new Set(['@types/node', 'knip', 'typescript']);
const COLLECTION = /^(?<collection>[^:]+):/v;
const PRUNED_DIRS = new Set(['node_modules', '.git', '.cache', '.artifacts', '.nx', '.venv', 'assets', 'dist', 'target', '.build', '.tmp', 'DerivedData', 'TestResults']);

// --- [MODELS] --------------------------------------------------------------------------

const NxConfig = Schema.fromJsonString(
    Schema.Struct({
        conformance: Schema.optionalKey(Schema.Struct({ rules: Schema.Array(Schema.Struct({ rule: Schema.String })) })),
        plugins: Schema.Array(Schema.Union([Schema.String, Schema.Struct({ plugin: Schema.String, options: Schema.optionalKey(Schema.Struct({ compiler: Schema.optionalKey(Schema.String), oxlintConfig: Schema.optionalKey(Schema.String), stylelintConfig: Schema.optionalKey(Schema.String) })) })])),
        sync: Schema.optionalKey(Schema.Struct({ globalGenerators: Schema.String.pipe(Schema.Array, Schema.optionalKey) })),
        targetDefaults: Schema.optionalKey(
            Schema.Record(
                Schema.String,
                Schema.Struct({ executor: Schema.optionalKey(Schema.String) }).pipe((row) => Schema.Union([row, Schema.Array(row)])),
            ),
        ),
    }),
);

const PackageManifest = Schema.fromJsonString(NxWorkspace.Dependencies);

const PnpmWorkspace = Schema.Struct({ pnpmfile: Schema.optionalKey(Schema.String) });

const decodeNxConfig = Schema.decodeEffect(NxConfig);
const decodePnpmWorkspace = Schema.decodeUnknownEffect(PnpmWorkspace);
const decodePackageManifest = Schema.decodeEffect(PackageManifest);

// --- [OPERATIONS] ----------------------------------------------------------------------

const concat = <A>(left: A | readonly A[] | undefined, right: A | readonly A[] | undefined): A[] | undefined => (left === undefined && right === undefined ? undefined : [...Array.ensure(left ?? []), ...Array.ensure(right ?? [])]);
const joined = (left: WorkspaceProjectConfig, right: WorkspaceProjectConfig): WorkspaceProjectConfig => ({ ...left, ...right, entry: concat(left.entry, right.entry), project: concat(left.project, right.project), ignoreDependencies: concat(left.ignoreDependencies, right.ignoreDependencies) });

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(() =>
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const top = dirname(import.meta.dirname);
        const suffixes = { manifests: Mod.manifest, packages: 'package.json', hostings: 'hosting.config.ts', tsconfigs: 'tsconfig.json', vitestConfigs: 'vitest.config.ts', corpora: 'fixtures/README.md' } as const;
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
        const benchmarkInputs = corpora
            .map(dirname)
            .filter((at) => roots.has(dirname(at)))
            .map((at): readonly [string, WorkspaceProjectConfig] => [dirname(at), { project: ['**/*!', `!${relative(dirname(at), at)}/**`] }]);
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
        const workspaceOf = (root: string): string => (root === '.' || roots.has(root) ? root : workspaceOf(dirname(root)));
        const graph = yield* Effect.try({ try: () => readCachedProjectGraph(), catch: (cause) => new Cause.UnknownError(cause, 'knip reads the project graph Nx caches when it runs this target') });
        const consumed = Array.groupBy(
            Record.values(graph.nodes)
                .filter(({ data }) => !tsconfigRoots.has(data.root))
                .flatMap(({ data }) => Record.values(data.targets ?? {}).flatMap(({ inputs = [] }) => inputs.flatMap((input) => (Predicate.isString(input) || !('externalDependencies' in input) ? [] : input.externalDependencies)).map((dependency) => ({ workspace: workspaceOf(data.root), dependency })))),
            Struct.get('workspace'),
        );
        const targetIgnores = yield* Effect.filterMapEffect(
            Record.toEntries(consumed),
            ([workspace, rows]) =>
                fs.readFileString(join(top, workspace, 'package.json')).pipe(
                    Effect.flatMap(decodePackageManifest),
                    Effect.map((manifest) => new Set(NxWorkspace.Dependencies.names(manifest))),
                    Effect.map((declared) => Array.dedupe(rows.map(Struct.get('dependency'))).filter((dependency) => declared.has(dependency) && !BUILTIN_IGNORED.has(dependency))),
                    Effect.map((deps) => (Array.isReadonlyArrayNonEmpty(deps) ? Result.succeed([workspace, { ignoreDependencies: deps }] as const) : Result.failVoid)),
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
                    [...text.replaceAll(/\/\*[\s\S]*?\*\//gv, '').matchAll(/@import\s+(?:url\(\s*)?(?:["'](?<imp>[^"']+)["']|(?<impBare>[^\s"'\)]+))\s*\)?|url\(\s*["']?(?<asset>(?:@[^\s"'\)\/]+\/|(?!data:|https?:|[#.\/])[^\s"'\).\/:]+\/)[^\s"'\)]+)["']?\s*\)/gv)]
                        .flatMap(({ groups }) => Array.fromNullishOr(groups?.['imp'] ?? groups?.['impBare'] ?? groups?.['asset']))
                        .map((specifier) => `import '${specifier}';`)
                        .join('\n'),
            },
            ignoreIssues: { 'products/apps/chrome/{mezrab,varaq}/package.json': ['subpaths'] },
            wrangler: { entry: ['cloudflare.config.ts', '**/*.worker.ts', '**/*.entry.ts'] },
            workspaces: Record.union(
                {
                    '.': { entry: vitestConfigs.filter((file) => !roots.has(dirname(file))), project: [], ignoreDependencies: ['@rasm/extendscript', 'oxfmt', ...optionOf('compiler'), ...collections, ...(nxConfig.conformance === undefined ? [] : ['@nx/conformance'])] },
                    'products/apps/adobe/atelier/server': { ignoreDependencies: ['@adobe/cc-ext-uxp-types', 'es5-shim'] },
                    'tests/support/typescript/bench': { entry: ['provider.config.ts', 'browser-provider.ts'] },
                },
                Record.map(
                    Array.groupBy([...entries, ...extensions, ...webApps, ...conformance, ...targetIgnores, ...benchmarkInputs], ([root]) => root),
                    (rows) => Array.reduce(rows, {}, (held: WorkspaceProjectConfig, [, derived]) => joined(held, derived)),
                ),
                joined,
            ),
        } satisfies KnipConfiguration;
    }).pipe(Effect.provide(layer), Effect.runPromise),
);
