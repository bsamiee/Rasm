import { existsSync } from 'node:fs';
import { join, posix, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { detectPackageManager, escapeGlob, getPackageManagerCommand, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getCatalogManager, getLockFileName, hashObject, isRelativePath, type PackageJson } from '@nx/devkit/internal';
import { evaluate } from '@rasm/nx/evaluate';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Function, Match, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { Tsconfig } from '#/tsconfig';

// --- [TYPES] ---------------------------------------------------------------------------

interface OxlintNode {
    readonly jsPlugins: readonly string[];
    readonly overrides: readonly { readonly files?: readonly string[]; readonly jsPlugins: readonly string[] }[];
    readonly extends: readonly (string | OxlintNode)[];
    readonly options?: { readonly denyWarnings?: boolean; readonly maxWarnings?: number };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'package.json';
const TSCONFIG = 'tsconfig.json';
const SCRIPTS = '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}';
const WORKSPACE_SOURCES = '**/*.{ts,mts,cts,js,mjs,cjs,json}';
const KNIP_COVERED = /\.(?:[cm]?[jt]sx?|json[5c]?|\{[cm]?[jt]sx?(?:,[cm]?[jt]sx?|,json[5c]?)*\})$/v;
const STYLESHEETS = '**/*.css';
const THEME_CONFIG = 'theme.config.ts';
const OXLINT_GLOB = '**/{.oxlintrc.json,.oxlintrc.jsonc,oxlint.config.ts,oxlint.config.mts}';
const MANAGER_ROWS = {
    pnpm: { lock: [['dedupe']], pending: [], prune: ['store', 'prune'], exact: true },
    npm: { lock: [['install'], ['dedupe']], pending: [['rebuild']], prune: ['cache', 'verify'], exact: true },
    yarn: { lock: [['install'], ['dedupe']], pending: [], prune: ['cache', 'clean'], exact: false },
    bun: { lock: [['install'], ['dedupe']], pending: [['install', '--force', '--frozen-lockfile']], prune: ['pm', 'cache', 'rm'], exact: false },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    ...Struct.Record(['outputPath', 'oxlintConfig', 'stylelintConfig', 'knipConfig', 'jscpdConfig'], Schema.optionalKey(Schema.NonEmptyString)),
    compiler: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('typescript'))),
    supported: Schema.optionalKey(Schema.Struct({ package: Schema.NonEmptyString, file: Schema.NonEmptyString, path: Schema.Array(Schema.String) })),
    aligned: Schema.optionalKey(Schema.Record(Schema.String, Schema.String.pipe(Schema.Array))),
    benchHarness: Schema.optionalKey(Schema.Struct({ package: Schema.NonEmptyString, entry: Schema.NonEmptyString })),
});
const KnipPlugins = Schema.Struct({
    Plugins: Schema.Record(
        Schema.String,
        Schema.Struct({
            config: Schema.Union([Schema.Array(Schema.String), Schema.declare(Predicate.isFunction)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            isRootOnly: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
            isEnabled: Schema.optionalKey(Schema.declare((value: unknown): value is (input: Record.ReadonlyRecord<string, unknown>) => unknown => Predicate.isFunction(value))),
        }),
    ),
});
const JscpdJson = Schema.fromJsonString(Schema.Struct({ pattern: Schema.String.pipe(Schema.NullOr, Schema.optionalKey), ignore: Schema.Array(Schema.String).pipe(Schema.optionalKey) }));
const OxlintNodeSchema: Schema.Codec<OxlintNode> = Schema.suspend(() =>
    Schema.Struct({
        jsPlugins: Schema.Array(Schema.String),
        overrides: Schema.Array(Schema.Struct({ files: Schema.String.pipe(Schema.Array, Schema.optionalKey), jsPlugins: Schema.Array(Schema.String) })),
        extends: Schema.Array(Schema.Union([Schema.String, OxlintNodeSchema])),
        options: Schema.Struct({ denyWarnings: Schema.optionalKey(Schema.Boolean), maxWarnings: Schema.optionalKey(Schema.Finite) }).pipe(Schema.optionalKey),
    }),
);
const OxlintReply = Schema.Struct({ oxlint: OxlintNodeSchema });
const StylelintReply = Schema.Struct({ specifiers: Schema.Array(Schema.String) });
const BenchReply = Schema.Struct({ modes: Schema.Record(Schema.String, Schema.Literals(['gated', 'update', 'diagnostic'])) });
const OxlintJsonRaw = Schema.Struct({
    jsPlugins: Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
    extends: Schema.Array(Schema.String).pipe(Schema.optionalKey),
    overrides: Schema.Struct({ files: Schema.String.pipe(Schema.Array, Schema.optionalKey), jsPlugins: Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey) }).pipe(Schema.Array, Schema.optionalKey),
    options: Schema.Struct({ denyWarnings: Schema.optionalKey(Schema.Boolean), maxWarnings: Schema.optionalKey(Schema.Finite) }).pipe(Schema.optionalKey),
});
const decodeOxlintJson = Schema.decodeUnknownEffect(OxlintJsonRaw);
const decodeDependencies = Schema.decodeOption(NxWorkspace.Dependencies);
const decodeKnipPlugins = Schema.decodeUnknownEffect(KnipPlugins);
const decodeExecutableFiles = Schema.decodeUnknownOption(Schema.Array(Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPublishable = (manifest: Partial<PackageJson>): boolean => manifest.version !== undefined && manifest.private !== true;
const pluginSpecifiers = (plugins: (typeof OxlintJsonRaw.Type)['jsPlugins']) => (plugins ?? []).map((entry) => (Predicate.isString(entry) ? entry : entry.specifier));

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/{${TSCONFIG},${MANIFEST},project.json}`,
    versionActions: '@nx/js/src/release/version-actions',
    options: Options,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, isProject, relativize, glob, executor, targetName, resolveOutput } = context;
        const manager = detectPackageManager(workspaceRoot);
        const managerCommands = getPackageManagerCommand(manager, workspaceRoot);
        const row = MANAGER_ROWS[manager];
        const publishBin = managerCommands.publishArgv('{args.file}', undefined, 'registry', '{args.distTag}').command;
        const help = (words: string, ...args: readonly string[]) => Plugin.help(`${context.exec()} ${words} --help`, ...args);
        const base = join(workspaceRoot, MANIFEST);
        const owners = new Map(
            new Set(context.configFiles.values().map(posix.dirname))
                .values()
                .filter((root) => (root === '.' ? context.configFiles.includes(MANIFEST) : isProject(root)))
                .map((root) => [root, root] as const),
        );
        const tsRoots = new Set(context.configFiles.flatMap((file) => (posix.basename(file) === TSCONFIG && owners.has(posix.dirname(file)) ? [posix.dirname(file)] : [])));
        const manifestFiles = context.configFiles.filter((file) => posix.basename(file) === MANIFEST && owners.has(posix.dirname(file)));
        const manifestRoots = new Set(manifestFiles.map(posix.dirname));
        const rootMissed = missed.includes(MANIFEST);
        const manifests = new Map<string, Partial<PackageJson> & { readonly os?: readonly string[] }>();
        const manifestOf = (root: string) => manifests.getOrInsertComputed(root, (at) => readJsonFile(join(workspaceRoot, at, MANIFEST)));
        const packageEntries = manifestFiles.flatMap((file) => {
            const root = posix.dirname(file);
            return root === '.' ? [] : [{ file, root, manifest: manifestOf(root) }];
        });
        const rootByPackageName = new Map(packageEntries.flatMap(({ root, manifest }) => (manifest.name === undefined ? [] : [[manifest.name, root] as const])));
        const closures = new Map<string, readonly string[]>();
        const closureOf = (root: string) =>
            closures.getOrInsertComputed(root, (at) =>
                at === '.'
                    ? []
                    : Reach.from([at], (from) =>
                          Option.toArray(decodeDependencies(manifestOf(from)))
                              .flatMap((deps) => NxWorkspace.Dependencies.names(deps, ['dependencies', 'devDependencies']))
                              .flatMap((dep) => Array.fromNullishOr(rootByPackageName.get(dep))),
                      ),
            );
        const closureSources = (root: string) => closureOf(root).map((at) => escapeGlob(posix.join(at, MANIFEST)));
        const platformsOf = (root: string) =>
            NxWorkspace.Platform.literals.filter((system) =>
                closureOf(root)
                    .map((at) => manifestOf(at).os ?? [])
                    .every((os) => !os.includes(`!${system}`) && (os.includes(system) || os.every((entry) => entry.startsWith('!')))),
            );
        const isForeignRoot = (root: string): boolean => !platformsOf(root).some((system) => system === platform);
        const missedTsconfigs = Array.dedupe([...missed.filter((file) => posix.basename(file) === TSCONFIG && owners.has(posix.dirname(file))), ...(rootMissed && tsRoots.has('.') ? [TSCONFIG] : [])]);
        const namedInputs = context.nxJsonConfiguration.namedInputs ?? {};
        const upstreamManifest = 'manifest' in namedInputs ? '^manifest' : `^{projectRoot}/${MANIFEST}`;

        yield* Array.match(missedTsconfigs, {
            onEmpty: () => Effect.void,
            onNonEmpty: (configs) => (NxWorkspace.findManifest(context.options.compiler, resolve(workspaceRoot, Array.headNonEmpty(configs))) === undefined ? Effect.fail(new Cause.UnknownError(undefined, `${context.options.compiler} does not resolve in ${workspaceRoot}`)) : Effect.void),
        });
        const readTsconfig = Tsconfig.createReader(workspaceRoot, owners, namedInputs, context.cacheRoot);
        const programs = Record.fromIterableWith(missedTsconfigs, (config) => [config, readTsconfig(config)] as const);

        const oxlintManifest = Array.isReadonlyArrayNonEmpty(missedTsconfigs) || rootMissed ? Option.fromUndefinedOr(NxWorkspace.findManifest('oxlint', base)) : Option.none();
        const stylelintConfig = Option.filter(Option.fromUndefinedOr(context.options.stylelintConfig), (config) => existsSync(join(workspaceRoot, config)));
        const stylelintManifest = Option.all({ manifest: Option.fromUndefinedOr(NxWorkspace.findManifest('stylelint', base)), config: stylelintConfig });
        const members = [...tsRoots].filter((root) => root !== '.');
        const [discovered, scanned, cssDiscovered] = yield* Effect.all(
            [
                Option.map(oxlintManifest, () => UndefinedOr.match(context.options.oxlintConfig, { onUndefined: () => glob([OXLINT_GLOB]), onDefined: (config) => Effect.sync(() => [[config].filter((at) => existsSync(join(workspaceRoot, at)))]) })).pipe(Effect.transposeOption),
                (rootMissed ? oxlintManifest : Option.none()).pipe(
                    Option.map(() =>
                        glob(
                            [SCRIPTS],
                            members.map((root) => posix.join(escapeGlob(root), '**')),
                        ),
                    ),
                    Effect.transposeOption,
                ),
                Option.map(stylelintManifest, () => glob([STYLESHEETS])).pipe(Effect.transposeOption),
            ],
            { concurrency: 'unbounded' },
        );
        const cssRoots = new Set(Array.filterMap(Option.getOrElse(cssDiscovered, Array.empty).flat(), (at) => Result.fromNullishOr(findProjectForPath(at, owners), Function.constVoid)));
        const stylelintData = yield* Option.map(
            stylelintManifest,
            Effect.fnUntraced(function* ({ manifest, config }) {
                const { specifiers, loaded } = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: StylelintReply, source: { workspaceRoot, file: config }, task: { kind: 'stylelint' } });
                const graph = Plugin.imports({ workspaceRoot, file: config, files: loaded, specifiers: ['stylelint', ...specifiers] });
                const covered = graph.workspace.map(({ root }) => posix.join(escapeGlob(root), WORKSPACE_SOURCES));
                const files = Array.dedupe([config, ...loaded]).filter((at) => !covered.some((sources) => posix.matchesGlob(at, sources)));
                return {
                    config,
                    staticInputs: [...files.map((at) => NxWorkspace.fileset(at)), ...graph.workspace.map(({ root }) => NxWorkspace.fileset(root, WORKSPACE_SOURCES))],
                    staticSources: Array.dedupe([...files, ...covered]),
                    staticExternal: Array.dedupe(['stylelint', ...graph.packages]),
                    dynamic: graph.dynamic,
                    installed: Array.dedupe([manifest, ...graph.installed, ...graph.dynamic.flatMap(Struct.get('installed'))]),
                    help: help('stylelint', '--fix'),
                };
            }),
        ).pipe(Effect.transposeOption);
        const unowned = Option.getOrElse(scanned, Array.empty).flat();
        const heads = Option.getOrElse(discovered, Array.empty).flat();

        const resolveSpecifiers = (config: string, folder: string, specs: readonly string[]) => {
            const [local, named] = Array.partition(specs, (spec) => (isRelativePath(spec) ? Result.succeed(posix.join(folder, spec)) : Result.fail(spec)));
            const resolved = Plugin.imports({ workspaceRoot, file: config, specifiers: named });
            return { local, workspace: resolved.workspace.map(Struct.get('root')), packages: resolved.packages, installed: resolved.installed };
        };

        const walkOxlint = (
            config: string,
            inline: OxlintNode | undefined,
            seen: ReadonlySet<string>,
        ): Effect.Effect<
            readonly {
                readonly files: readonly string[];
                readonly workspace: readonly string[];
                readonly packages: readonly string[];
                readonly installed: readonly string[];
                readonly overrides: readonly { readonly files?: readonly string[]; readonly local: readonly string[]; readonly workspace: readonly string[]; readonly packages: readonly string[]; readonly installed: readonly string[] }[];
                readonly denyWarnings?: boolean | undefined;
                readonly maxWarnings?: number | undefined;
            }[],
            Error
        > =>
            Effect.gen(function* () {
                const { node, loaded } =
                    inline === undefined
                        ? yield* /\.jsonc?$/v.test(config)
                              ? Effect.try({ try: (): unknown => readJsonFile(join(workspaceRoot, config)), catch: (cause) => new Cause.UnknownError(cause, `${config} does not parse as an oxlint configuration`) }).pipe(
                                    Effect.flatMap(decodeOxlintJson),
                                    Effect.map(({ jsPlugins, overrides = [], extends: bases = [], options }) => ({
                                        node: { jsPlugins: pluginSpecifiers(jsPlugins), overrides: overrides.map((entry) => ({ ...(entry.files !== undefined && { files: entry.files }), jsPlugins: pluginSpecifiers(entry.jsPlugins) })), extends: bases, ...(options !== undefined && { options }) },
                                        loaded: [config],
                                    })),
                                )
                              : evaluate({ worker: import.meta.resolve('#/worker'), reply: OxlintReply, source: { workspaceRoot, file: config }, task: { kind: 'oxlint' } }).pipe(Effect.map(({ oxlint, loaded: filesLoaded }) => ({ node: oxlint, loaded: filesLoaded })))
                        : { node: inline, loaded: Array.empty<string>() };
                const folder = posix.dirname(config);
                const top = resolveSpecifiers(config, folder, node.jsPlugins);
                const overrides = node.overrides.flatMap(({ files, jsPlugins }) => (jsPlugins.length > 0 ? [{ ...(files !== undefined && { files }), ...resolveSpecifiers(config, folder, jsPlugins) }] : []));
                const below = yield* Effect.forEach(
                    node.extends.toReversed().filter((extended) => !Predicate.isString(extended) || !seen.has(posix.join(folder, extended))),
                    (extended) => (Predicate.isString(extended) ? walkOxlint(posix.join(folder, extended), undefined, seen.union(new Set([posix.join(folder, extended)]))) : walkOxlint(config, extended, seen)),
                );
                return [{ files: Array.dedupe([...loaded, ...top.local]), workspace: top.workspace, packages: top.packages, installed: top.installed, overrides, denyWarnings: node.options?.denyWarnings, maxWarnings: node.options?.maxWarnings }, ...below.flat()];
            });

        const governing = yield* Effect.forEach(heads, (config) =>
            walkOxlint(config, undefined, new Set([config])).pipe(
                Effect.map((links) => ({
                    config,
                    files: Array.dedupe(links.flatMap(Struct.get('files'))),
                    workspace: Array.dedupe(links.flatMap(Struct.get('workspace'))),
                    packages: Array.dedupe(links.flatMap(Struct.get('packages'))),
                    installed: Array.dedupe(links.flatMap(Struct.get('installed'))),
                    overrides: links.flatMap(Struct.get('overrides')),
                    denyWarnings: links.find((entry) => entry.denyWarnings !== undefined)?.denyWarnings,
                    maxWarnings: links.find((entry) => entry.maxWarnings !== undefined)?.maxWarnings,
                })),
            ),
        );
        const overrideGlobs = Array.dedupe(governing.flatMap(({ overrides }) => overrides.flatMap(({ files = [] }) => files)));
        const overrideMatches = new Map(Array.isReadonlyArrayNonEmpty(overrideGlobs) ? Iterator.zip([overrideGlobs, yield* glob(overrideGlobs)]).map(([pattern, matched]) => [pattern, new Set(Array.filterMap(matched, (at) => Result.fromNullishOr(findProjectForPath(at, owners), Function.constVoid)))] as const) : []);

        const catalogManager = getCatalogManager(workspaceRoot);
        const catalogFiles = catalogManager?.getCatalogDefinitionFilePaths() ?? [];
        const catalogDefinitions = catalogManager?.getCatalogDefinitions(workspaceRoot) ?? null;
        const compilerDeps = [context.options.compiler, ...Array.fromNullishOr(context.options.supported?.package)];
        const descendants = Map.groupBy(
            owners.keys().flatMap((child) => NxWorkspace.ancestors(child).map((parent) => ({ child, parent }))),
            Struct.get('parent'),
        );
        const emptyStylelint = { check: Option.none<Plugin['TargetRow']>(), fix: Option.none<Plugin['TargetRow']>(), sources: Array.empty<string>(), installed: Array.empty<string>() };
        const stylelintDependsOn = ['...', targetName('codegen'), `^${targetName('codegen')}`];
        const stylelintTargets = (root: string, hasOxlint: boolean) =>
            Option.match(root !== '.' && cssRoots.has(root) ? stylelintData : Option.none(), {
                onNone: () => ({ ...emptyStylelint, sources: Option.isSome(stylelintData) && root !== '.' ? [posix.join(escapeGlob(root), STYLESHEETS)] : Array.empty<string>() }),
                onSome: ({ config, staticInputs, staticSources, staticExternal, dynamic, installed, help: stylelintHelp }) => {
                    const nested = (descendants.get(root) ?? []).map(({ child }) => posix.relative(root, child));
                    const themeConfig = posix.join(root, THEME_CONFIG);
                    const hasThemeConfig = existsSync(join(workspaceRoot, themeConfig));
                    const manifest = manifestRoots.has(root) ? manifestOf(root) : undefined;
                    const declared = new Set([...Array.fromNullishOr(manifest?.name), ...(manifest === undefined ? [] : decodeDependencies(manifest).pipe(Option.map(NxWorkspace.Dependencies.names), Option.getOrElse(Array.empty)))]);
                    const matched = dynamic.filter(({ name }) => declared.has(name));
                    const extra = hasThemeConfig ? Plugin.imports({ workspaceRoot, file: themeConfig }) : { workspace: matched.flatMap(Struct.get('workspace')), packages: matched.flatMap(Struct.get('packages')), installed: matched.flatMap(Struct.get('installed')) };
                    const extraRoots = Array.dedupe(extra.workspace.map(Struct.get('root')));
                    const inputs = Plugin.joinInputs([
                        posix.join('{projectRoot}', STYLESHEETS),
                        ...nested.map((child) => `!${posix.join('{projectRoot}', escapeGlob(child), '**')}`),
                        `^${posix.join('{projectRoot}', STYLESHEETS)}`,
                        ...(hasThemeConfig ? [posix.join('{projectRoot}', THEME_CONFIG)] : []),
                        ...staticInputs,
                        ...extraRoots.map((depRoot) => NxWorkspace.fileset(depRoot, WORKSPACE_SOURCES)),
                        { externalDependencies: [...staticExternal, ...extra.packages] },
                    ]);
                    const baseArgs = ['stylelint', '--config', posix.relative(root, config), ...nested.flatMap((child) => ['--ignore-pattern', `${child}/**`])];
                    const env = { NODE_OPTIONS: '--throw-deprecation' };
                    return {
                        check: Option.some<Plugin['TargetRow']>({
                            verb: 'check',
                            tool: 'stylelint',
                            technology: 'stylelint',
                            target: { executor: 'nx:run-commands', options: { command: [...baseArgs, STYLESHEETS], cwd: root, env }, dependsOn: stylelintDependsOn, cache: true, inputs, metadata: { description: 'Checks project stylesheets with Stylelint', help: stylelintHelp } },
                        }),
                        fix: Option.some<Plugin['TargetRow']>({
                            verb: 'fix',
                            ...(hasOxlint && { tool: 'stylelint' }),
                            technology: 'stylelint',
                            target: { executor: 'nx:run-commands', options: { command: [...baseArgs, '--fix', STYLESHEETS], cwd: root, env }, inputs, metadata: { description: 'Applies Stylelint fixes to project stylesheets', help: stylelintHelp } },
                        }),
                        sources: [posix.join(escapeGlob(root), STYLESHEETS), escapeGlob(themeConfig), ...staticSources, ...extraRoots.map((depRoot) => posix.join(escapeGlob(depRoot), WORKSPACE_SOURCES))],
                        installed: Array.dedupe([...installed, ...extra.installed]),
                    };
                },
            });

        const linter = Option.map(oxlintManifest, (manifest) => {
            const backends = ['tsrs', 'oxlint-tsgolint'].filter((name) => NxWorkspace.findManifest(name, base) !== undefined);
            const configurationsByRoot = new Map(governing.map((entry) => [posix.dirname(entry.config), entry] as const));
            return (folder: string) =>
                Option.map(
                    Option.liftPredicate(folder, (at) => at !== '.' || unowned.length > 0),
                    (root) => {
                        const above = NxWorkspace.ancestorsOrSelf(root);
                        const held = context.options.oxlintConfig === undefined ? governing.filter(({ config }) => above.includes(posix.dirname(config)) || NxWorkspace.ancestors(config).includes(root)) : governing;
                        const closest =
                            context.options.oxlintConfig === undefined
                                ? above
                                      .values()
                                      .map((at) => configurationsByRoot.get(at))
                                      .find(Predicate.isNotUndefined)
                                : held[0];
                        const nestedProjectRoots = root === '.' ? [] : (descendants.get(root) ?? []).flatMap(({ child }) => (tsRoots.has(child) ? [child] : []));
                        const activeOverrides = held.flatMap(({ overrides }) => overrides.filter(({ files }) => files === undefined || root === '.' || files.some((pattern) => overrideMatches.get(pattern)?.has(root) === true)));
                        const configFiles = Array.dedupe([...held.flatMap(Struct.get('files')), ...activeOverrides.flatMap(Struct.get('local'))]);
                        const workspace = Array.dedupe([...held.flatMap(Struct.get('workspace')), ...activeOverrides.flatMap(Struct.get('workspace'))]);
                        return {
                            options: {
                                ...(context.options.oxlintConfig !== undefined && { config: context.options.oxlintConfig }),
                                ...(closest?.denyWarnings === true && { denyWarnings: true }),
                                ...(closest?.maxWarnings !== undefined && { maxWarnings: closest.maxWarnings }),
                                ...(nestedProjectRoots.length > 0 && { nestedProjectRoots }),
                                ...(root === '.' && { lintFilePatterns: unowned }),
                            },
                            inputs: [
                                ...[...(root === '.' ? unowned : []), ...configFiles].map((at) => NxWorkspace.fileset(at)),
                                ...workspace.map((at) => NxWorkspace.fileset(at, WORKSPACE_SOURCES)),
                                ...(root === '.' ? [] : [posix.join('{projectRoot}', SCRIPTS)]),
                                { externalDependencies: Array.dedupe(['oxlint', ...backends, ...held.flatMap(Struct.get('packages')), ...activeOverrides.flatMap(Struct.get('packages'))]) },
                            ],
                            sources: [...configFiles, ...workspace.map((at) => posix.join(escapeGlob(at), WORKSPACE_SOURCES))],
                            installed: Array.dedupe([manifest, ...held.flatMap(Struct.get('installed')), ...activeOverrides.flatMap(Struct.get('installed'))]),
                            help: help('oxlint', '--type-check'),
                        };
                    },
                );
        });
        const oxlintRows = (
            data: { readonly options: Record.ReadonlyRecord<string, unknown>; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly help: ReturnType<typeof help> },
            spec: { readonly checkDependsOn: NonNullable<TargetConfiguration['dependsOn']>; readonly fixDependsOn: NonNullable<TargetConfiguration['dependsOn']>; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly splitFix: boolean; readonly fixDescription: string },
        ): readonly Plugin['TargetRow'][] => [
            { verb: 'check', tool: 'oxlint', technology: 'oxlint', target: { executor: '@nx/oxlint:lint', options: data.options, dependsOn: spec.checkDependsOn, cache: true, inputs: spec.inputs, metadata: { description: 'Checks Oxlint rules', help: data.help } } },
            { verb: 'fix', ...(spec.splitFix && { tool: 'oxlint' }), technology: 'oxlint', target: { executor: '@nx/oxlint:lint', options: { fix: true, ...data.options }, dependsOn: spec.fixDependsOn, inputs: spec.inputs, metadata: { description: spec.fixDescription, help: data.help } } },
        ];

        const packInputs = ['default', upstreamManifest, ...('version' in namedInputs ? ['^version'] : []), { dependentTasksOutputFiles: '**/*', transitive: true }];
        const packFolder = (root: string) => (context.options.outputPath === undefined ? root : resolveOutput(context.options.outputPath, root));
        const publintRow = (root: string, manifest: Partial<PackageJson>): Plugin['TargetRow'] => ({
            verb: 'check',
            tool: 'publint',
            technology: 'publint',
            target: {
                executor: 'nx:run-commands',
                options: { command: ['publint', 'run', posix.join(packFolder(root), `${NxWorkspace.slug(manifest.name ?? posix.basename(root))}${manager === 'pnpm' || manager === 'yarn' ? '' : `-${manifest.version ?? ''}`}.tgz`), '--strict'] },
                dependsOn: [targetName('pack')],
                cache: true,
                inputs: [{ dependentTasksOutputFiles: '**/*.tgz' }, { externalDependencies: ['publint'] }],
                metadata: { description: 'Checks the packed tarball against package.json with publint', help: help('publint run', '--level', 'warning') },
            },
        });
        const synced = NxWorkspace.findManifest('@nx/js', base) === undefined ? {} : { syncGenerators: ['@nx/js:typescript-sync'] };
        const dependsOn = ['...', targetName('codegen'), targetName('typegen'), `^${targetName('codegen')}`, `^${targetName('typegen')}`, `^${targetName('build', 'tsc')}`];
        const tscCheckRow = (program: { readonly commands: readonly Array.NonEmptyReadonlyArray<string>[]; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly informed: readonly string[] }, cwd: string): Plugin['TargetRow'] => ({
            verb: 'check',
            tool: 'tsc',
            technology: 'typescript',
            target: {
                executor: executor('build'),
                options: { commands: program.commands, cwd },
                dependsOn,
                cache: true,
                inputs: Plugin.joinInputs([...program.inputs, { externalDependencies: [...compilerDeps] }]),
                ...(program.informed.length > 0 && { outputs: program.informed.map((at) => NxWorkspace.fileset(at)) }),
                ...synced,
                metadata: { description: 'Checks TypeScript types', help: help('tsc', '--extendedDiagnostics') },
            },
        });

        const handleNode = {
            unregistered: (file: string, root: string) => Effect.succeed(context.unregistered(root, [escapeGlob(file)])),
            foreignTsconfig: (file: string, root: string) => Effect.succeed({ sources: Array.dedupe([escapeGlob(file), ...closureSources(root)]) }),
            tsconfig: Effect.fnUntraced(function* (file: string, root: string) {
                const program = yield* Effect.fromNullishOr(programs[file]).pipe(Effect.flatMap(Effect.fromResult));
                const activeSub = root !== '.' && program.commands.length > 0;
                const emitting = program.outputs.length > 0;
                const manifest = manifestRoots.has(root) ? manifestOf(root) : undefined;
                const published = root !== '.' && manifest !== undefined && isPublishable(manifest);
                const publint = published ? NxWorkspace.findManifest('publint', join(workspaceRoot, root, MANIFEST)) : undefined;
                const linted = activeSub ? Option.flatMap(linter, (forProject) => forProject(root)) : Option.none();
                const checkDependsOn = emitting ? [...dependsOn, targetName('build', 'tsc')] : dependsOn;
                const stylelint = stylelintTargets(root, Option.isSome(linted));
                const targets: readonly Plugin['TargetRow'][] = [
                    ...(emitting
                        ? [
                              {
                                  verb: 'build',
                                  tool: 'tsc',
                                  technology: 'typescript',
                                  target: {
                                      executor: executor('build'),
                                      options: { commands: program.commands, ...(Array.isReadonlyArrayNonEmpty(program.cleared) && { stale: program.cleared.map((at) => posix.relative(root, at)) }), cwd: root },
                                      dependsOn,
                                      cache: true,
                                      inputs: Plugin.joinInputs([...program.inputs, { externalDependencies: [...compilerDeps] }]),
                                      outputs: Array.dedupe([...program.outputs, ...program.informed]).map((at) => posix.join('{workspaceRoot}', at)),
                                      ...synced,
                                      metadata: { description: `${Array.isReadonlyArrayEmpty(program.cleared) ? 'Emits' : 'Removes earlier outputs and build information, then emits'} JavaScript and declarations, type-checking every program it builds`, help: help('tsc', '--listEmittedFiles') },
                                  } satisfies TargetConfiguration,
                              },
                          ]
                        : []),
                    ...(emitting && published ? [{ verb: 'pack', target: { dependsOn: ['...', targetName('build')] } satisfies TargetConfiguration }] : []),
                    ...(activeSub && !emitting ? [tscCheckRow(program, root)] : []),
                    ...Option.toArray(linted).flatMap((data) => oxlintRows(data, { checkDependsOn, fixDependsOn: dependsOn, inputs: Plugin.joinInputs([...program.inputs, ...data.inputs]), splitFix: Option.isSome(stylelint.fix), fixDescription: 'Applies oxlint fixes to files of the project folder' })),
                    ...(publint !== undefined && manifest !== undefined ? [publintRow(root, manifest)] : []),
                    ...Option.toArray(stylelint.check),
                    ...Option.toArray(stylelint.fix),
                ];
                return {
                    ...(Array.isReadonlyArrayNonEmpty(targets) && { projects: { [root]: { ...(!manifestRoots.has(root) && { metadata: { technologies: ['typescript'] } }), targets } } }),
                    sources: Array.dedupe([...program.sources, ...(manifest === undefined ? [] : closureSources(root)), ...Option.toArray(linted).flatMap(Struct.get('sources')), ...(context.options.oxlintConfig === undefined && Option.isSome(linted) ? [OXLINT_GLOB] : []), ...stylelint.sources]),
                    listings: Array.dedupe([posix.join(escapeGlob(root), `**/{${MANIFEST},${TSCONFIG},project.json}`), ...overrideGlobs]),
                    installed: Array.dedupe([...program.installed, ...Option.toArray(linted).flatMap(Struct.get('installed')), ...stylelint.installed, ...Array.fromNullishOr(publint)]),
                };
            }),
            manifestedProject: (file: string, root: string) => Effect.succeed({ sources: [escapeGlob(file)], listings: [escapeGlob(posix.join(root, MANIFEST))] }),
            rootManifest: Effect.fnUntraced(function* () {
                const jscpd = yield* UndefinedOr.match(context.options.jscpdConfig, {
                    onUndefined: () => Effect.succeedNone,
                    onDefined: (config) =>
                        NxWorkspace.decodeOptionalFile(JscpdJson, config, { root: workspaceRoot }).pipe(
                            Effect.map(
                                Option.map(({ pattern, ignore = [] }): Plugin['TargetRow'] => ({
                                    verb: 'check',
                                    tool: 'jscpd',
                                    technology: 'jscpd',
                                    target: {
                                        executor: 'nx:run-commands',
                                        options: { command: ['jscpd', '--config', config, '.'], cwd: '.' },
                                        cache: true,
                                        inputs: [posix.join('{workspaceRoot}', pattern ?? '**/*'), ...ignore.map((ignored) => posix.join('!{workspaceRoot}', ignored)), NxWorkspace.fileset(config), { runtime: 'jscpd --version' }],
                                        metadata: { description: 'Checks duplicated code jscpd selects', help: Plugin.help('jscpd --help', '--min-lines', '5') },
                                    },
                                })),
                            ),
                        ),
                });
                const foreign = packageEntries.flatMap(({ root, manifest }) => (manifest.name !== undefined && isForeignRoot(root) ? [`!${manifest.name}`] : []));
                const workspaces = packageEntries.flatMap(({ root, manifest }) => (manifest.name !== undefined && !isForeignRoot(root) ? [{ root, name: manifest.name }] : []));
                const compiled = yield* Effect.forEach(
                    workspaces.filter(({ root }) => tsRoots.has(root)),
                    ({ root, name }) => {
                        const config = posix.join(root, TSCONFIG);
                        return Effect.fromResult(programs[config] ?? readTsconfig(config)).pipe(Effect.map((program) => ({ name, program })));
                    },
                );
                const emitting = compiled.flatMap(({ name, program }) => (Array.isReadonlyArrayNonEmpty(program.outputs) ? [name] : []));
                const generating = workspaces.some(({ root }) => targetName('codegen') in context.readDeclaredTargets(root));
                const rootManifest = manifestOf('.');
                const allWorkspaceDeps = new Set([rootManifest, ...packageEntries.values().map(Struct.get('manifest'))].flatMap((manifest) => Option.match(decodeDependencies(manifest), { onNone: Array.empty<string>, onSome: (deps) => NxWorkspace.Dependencies.names(deps) })));
                const knip = yield* UndefinedOr.match(NxWorkspace.findManifest('knip', base), {
                    onUndefined: () => Effect.succeedNone,
                    onDefined: (manifest) =>
                        Effect.tryPromise({ try: (): Promise<unknown> => import(new URL('dist/plugins.js', pathToFileURL(manifest)).href), catch: (cause) => new Cause.UnknownError(cause, `${manifest} holds no knip plugin map at dist/plugins.js`) }).pipe(
                            Effect.flatMap(decodeKnipPlugins),
                            Effect.flatMap(({ Plugins }) =>
                                Effect.filter(
                                    Record.values(Plugins),
                                    ({ isEnabled }) =>
                                        UndefinedOr.match(isEnabled, {
                                            onUndefined: () => Effect.succeed(false),
                                            onDefined: (checkEnabled) =>
                                                Effect.tryPromise({ try: () => Promise.resolve(checkEnabled({ cwd: workspaceRoot, rootCwd: workspaceRoot, manifest: rootManifest, dependencies: allWorkspaceDeps, config: {}, getScriptCommands: Array.empty })), catch: Function.constFalse }).pipe(
                                                    Effect.map(Boolean),
                                                    Effect.orElseSucceed(Function.constFalse),
                                                ),
                                        }),
                                    { concurrency: 'unbounded' },
                                ),
                            ),
                            Effect.map((enabled) => {
                                const extraGlobs = Array.dedupe(enabled.flatMap(({ config, isRootOnly }) => (Predicate.isFunction(config) ? [] : config).flatMap((at) => (KNIP_COVERED.test(at) ? [] : [posix.join(isRootOnly ? '{workspaceRoot}' : '{workspaceRoot}/**', at)]))));
                                return Option.some({
                                    installed: [manifest],
                                    row: {
                                        verb: 'check',
                                        tool: 'knip',
                                        technology: 'knip',
                                        target: {
                                            executor: 'nx:run-commands',
                                            options: { command: ['knip', '--cache', '--cache-location', posix.join(context.cacheRoot, 'knip'), ...Array.fromNullishOr(context.options.knipConfig).flatMap((at) => ['--config', at]), ...foreign.flatMap((w) => ['--workspace', w])], cwd: '.' },
                                            dependsOn: [...(generating ? [{ projects: workspaces.map(Struct.get('name')), target: targetName('codegen') }] : []), ...Array.match(emitting, { onEmpty: Array.empty, onNonEmpty: (projects) => [{ projects, target: targetName('build', 'tsc') }] })],
                                            cache: true,
                                            inputs: [
                                                '{workspaceRoot}/**/*.{js,mjs,cjs,jsx,ts,tsx,mts,cts,json,jsonc,json5}',
                                                ...extraGlobs,
                                                ...Array.fromNullishOr(context.options.knipConfig).map((config) => NxWorkspace.fileset(config)),
                                                NxWorkspace.fileset(getLockFileName(manager)),
                                                { dependentTasksOutputFiles: '**/*.d.{ts,cts,mts}' },
                                                { externalDependencies: ['knip'] },
                                            ],
                                            metadata: { description: 'Checks workspace knip analysis', help: help('knip', '--production') },
                                        },
                                    } satisfies Plugin['TargetRow'],
                                });
                            }),
                        ),
                });
                const rootProgram = yield* UndefinedOr.match(programs[TSCONFIG], { onUndefined: () => Effect.succeedNone, onDefined: (result) => result.pipe(Effect.fromResult, Effect.asSome) });
                const rootOxlint = Option.flatMap(linter, (forProject) => forProject('.'));
                const prune: Array.NonEmptyReadonlyArray<string> = [manager, ...row.prune];
                const knipCache = knip.pipe(Option.as(posix.join(context.cacheRoot, 'knip')), Option.toArray);
                return {
                    projects: {
                        '.': {
                            metadata: { technologies: ['typescript', manager] },
                            targets: [
                                ...Option.filter(rootProgram, ({ commands, outputs }) => commands.length > 0 && outputs.length === 0).pipe(
                                    Option.map((program) => tscCheckRow(program, '.')),
                                    Option.toArray,
                                ),
                                ...Option.toArray(rootOxlint).flatMap((data) => oxlintRows(data, { checkDependsOn: dependsOn, fixDependsOn: dependsOn, inputs: Plugin.joinInputs(data.inputs), splitFix: false, fixDescription: 'Applies oxlint fixes to files outside every other TypeScript project' })),
                                ...Option.match(knip, { onNone: Array.empty, onSome: ({ row: knipRow }) => [knipRow] }),
                                ...Option.toArray(jscpd),
                                context.upgrade({
                                    technology: manager,
                                    options: {
                                        commands: [
                                            {
                                                executor: executor('upgrade'),
                                                options: {
                                                    ...(context.options.supported !== undefined && { supported: context.options.supported }),
                                                    ...(context.options.aligned !== undefined && { aligned: context.options.aligned }),
                                                    lock: row.lock.map(Array.prepend(manager)),
                                                    unscripted: [managerCommands.ignoreScriptsFlag ?? '--mode=skip-build'],
                                                    pending: row.pending.map(Array.prepend(manager)),
                                                    ...(row.exact && { prune: [prune] }),
                                                },
                                            },
                                        ],
                                    },
                                    inputs: [],
                                    description: `Upgrades exact dependency pins and updates the ${manager} lockfile${row.exact ? `, then removes store packages no registered lockfile reads once a pin moves` : ''}`,
                                    help: `${context.exec()} nx run --help`,
                                }),
                            ],
                            clean: {
                                cacheCommands: [prune],
                                cacheFolders: [{ variable: 'NODE_COMPILE_CACHE' }],
                                cachePatterns: knipCache,
                                metadata: { description: `Under configuration cache, runs ${prune.join(' ')} and empties NODE_COMPILE_CACHE${knipCache.map((at) => ` and ${at}`).join('')}`, help: Plugin.help(`${prune.join(' ')} --help`) },
                            },
                        },
                    },
                    sources: Array.dedupe([
                        MANIFEST,
                        TSCONFIG,
                        ...Array.fromNullishOr(context.options.jscpdConfig),
                        `*/**/${MANIFEST}`,
                        ...Array.fromNullishOr(context.options.knipConfig),
                        ...Option.toArray(stylelintConfig),
                        ...Option.toArray(rootProgram).flatMap(Struct.get('sources')),
                        ...compiled.flatMap(({ program }) => program.sources),
                        ...workspaces.map(({ root }) => escapeGlob(posix.join(root, 'project.json'))),
                        ...Option.toArray(rootOxlint).flatMap(Struct.get('sources')),
                        ...(context.options.oxlintConfig === undefined ? oxlintManifest.pipe(Option.as(OXLINT_GLOB), Option.toArray) : [context.options.oxlintConfig]),
                    ]),
                    listings: Array.dedupe(['.github/workflows/*.{yml,yaml}', ...(Option.isSome(oxlintManifest) ? [`**/${TSCONFIG}`, SCRIPTS] : [])]),
                    installed: Array.dedupe([...Option.toArray(knip).flatMap(Struct.get('installed')), ...Option.toArray(rootProgram).flatMap(Struct.get('installed')), ...Option.toArray(oxlintManifest), ...Option.toArray(stylelintData).flatMap(Struct.get('installed'))]),
                };
            }),
            project: Effect.fnUntraced(function* (file: string, root: string) {
                const manifest = manifestRoots.has(root) ? manifestOf(root) : undefined;
                const publishable = manifest !== undefined && isPublishable(manifest);
                const buildFiles = decodeExecutableFiles(manifest?.publishConfig?.['executableFiles'])
                    .pipe(Option.getOrElse(Array.empty<string>))
                    .map((at) => posix.join(root, at));
                const hasTs = tsRoots.has(root);
                const publint = publishable && !hasTs ? NxWorkspace.findManifest('publint', join(workspaceRoot, file)) : undefined;
                const harnessEntry = Option.fromUndefinedOr(context.options.benchHarness).pipe(
                    Option.filter(({ package: library }) => manifest !== undefined && Option.exists(decodeDependencies(manifest), (deps) => NxWorkspace.Dependencies.names(deps).includes(library))),
                    Option.map(Struct.get('entry')),
                );
                const harness = yield* harnessEntry.pipe(
                    Option.filter((entry) => existsSync(join(workspaceRoot, root, entry))),
                    Option.map((entry) => evaluate({ worker: import.meta.resolve('#/worker'), reply: BenchReply, source: { workspaceRoot, file: posix.join(root, entry) }, task: { kind: 'bench' } }).pipe(Effect.map((declared) => ({ entry, ...declared })))),
                    Effect.transposeOption,
                );
                const stylelint = hasTs ? emptyStylelint : stylelintTargets(root, false);
                const cloudflare = posix.join(root, 'cloudflare.config.ts');
                const config = join(workspaceRoot, cloudflare);
                const worker = existsSync(config)
                    ? yield* Effect.tryPromise({ try: () => import('@cloudflare/config').then(({ loadConfig }) => loadConfig(config)), catch: (cause) => new Cause.UnknownError(cause, `${cloudflare} does not load as a Cloudflare config`) }).pipe(
                          Effect.map(({ dependencies }) => {
                              const sources = Array.dedupe([cloudflare, ...dependencies.values().map(relativize).filter(NxWorkspace.isContained)]);
                              return {
                                  sources,
                                  installed: Array.dedupe([config, import.meta.url].flatMap((from) => Array.fromNullishOr(NxWorkspace.findManifest('@cloudflare/config', from)))),
                                  target: {
                                      executor: executor('typegen'),
                                      options: { outputPath: posix.join(root, '.cloudflare/types/index.d.ts'), includeRuntime: NxWorkspace.findManifest('@cloudflare/workers-types', config) === undefined },
                                      cache: true,
                                      inputs: [...sources.map((source) => NxWorkspace.fileset(source)), { externalDependencies: ['@cloudflare/config', '@cloudflare/runtime-types'] }],
                                      outputs: ['{options.outputPath}'],
                                      metadata: { description: 'Generates Worker binding types with optional workerd runtime types' },
                                  } satisfies TargetConfiguration,
                              };
                          }),
                          Effect.asSome,
                      )
                    : Option.none();
                const catalogDigest =
                    manifest !== undefined && publishable && catalogManager !== null && catalogDefinitions !== null
                        ? decodeDependencies(manifest).pipe(
                              Option.map((deps) =>
                                  Struct.keys(NxWorkspace.Dependencies.fields)
                                      .flatMap((section) =>
                                          Record.toEntries(deps[section]).flatMap(([pkg, range]) =>
                                              catalogManager.isCatalogReference(range)
                                                  ? [
                                                        [
                                                            section,
                                                            pkg,
                                                            range,
                                                            Option.fromNullishOr(catalogManager.parseCatalogReference(range)).pipe(
                                                                Option.flatMap((parsed) => Option.fromUndefinedOr(parsed.isDefaultCatalog ? catalogDefinitions.catalog?.[pkg] : UndefinedOr.map(parsed.catalogName, (catalogName) => catalogDefinitions.catalogs?.[catalogName]?.[pkg]))),
                                                                Option.getOrNull,
                                                            ),
                                                        ] as const,
                                                    ]
                                                  : [],
                                          ),
                                      )
                                      .toSorted(([aSec, aPkg], [bSec, bPkg]) => Order.String(aSec, bSec) || Order.String(aPkg, bPkg)),
                              ),
                              Option.filter((entries) => entries.length > 0),
                              Option.map((entries) => hashObject(entries)),
                              Option.getOrUndefined,
                          )
                        : undefined;
                const targets: readonly Plugin['TargetRow'][] = [
                    ...(publishable
                        ? [
                              {
                                  verb: 'pack',
                                  release: true,
                                  technology: 'npm',
                                  target: {
                                      executor: executor('pack'),
                                      options: { outputPath: packFolder(root), ...(catalogDigest !== undefined && { catalogDigest }) },
                                      dependsOn: ['...', targetName('codegen')],
                                      cache: true,
                                      inputs: packInputs,
                                      outputs: [NxWorkspace.fileset(packFolder(root), '*.tgz')],
                                      metadata: { description: 'Packs the package tarball', help: Plugin.help(`${manager} pack --help`, '--json') },
                                  } satisfies TargetConfiguration,
                              },
                              context.publish({
                                  technology: manager,
                                  dependsOn: [targetName('pack')],
                                  files: ['**/*.tgz'],
                                  options: { commands: [[publishBin, 'publish', '--tag', '{args.distTag}', '{args.file}']], preview: [[publishBin, 'publish', '--dry-run', '--tag', '{args.distTag}', '{args.file}']], credentials: ['ACTIONS_ID_TOKEN_REQUEST_URL'] },
                                  description: 'Publishes the packed tarball to the registry under the dist-tag of the release version',
                                  help: `${publishBin} publish --help`,
                              }),
                          ]
                        : []),
                    ...(publint !== undefined && manifest !== undefined ? [publintRow(root, manifest)] : []),
                    ...Option.toArray(stylelint.check),
                    ...Option.toArray(stylelint.fix),
                    ...worker.pipe(
                        Option.map(({ target }) => ({ verb: 'typegen', technology: 'cloudflare', target })),
                        Option.toArray,
                    ),
                    ...Option.toArray(harness).map(({ entry, modes }) =>
                        Plugin.bench(context, {
                            executor: 'nx:run-commands',
                            description: `Measures the suites of benchmark harness ${entry} against the committed baseline`,
                            help: `node ${entry} --help`,
                            options: { command: ['node', entry], cwd: root },
                            configurations: {
                                ...Record.mapEntries(Record.remove(modes, 'default'), (_, mode) => [mode, { args: [`--mode=${mode}`] }]),
                                ...Record.mapEntries(
                                    Record.filter(modes, (role, mode) => role === 'update' && mode !== 'default'),
                                    (_, mode) => [`${mode}-force`, { args: [`--mode=${mode}`, '--forceBaselineReset'] }],
                                ),
                                ...(modes['default'] === 'gated' && { paired: { args: [`--base-ref=${getBaseRef(context.nxJsonConfiguration)}`] } }),
                            },
                        }),
                    ),
                ];
                const technologies = [...(hasTs && manifest !== undefined ? ['typescript'] : []), ...(publishable ? ['npm'] : []), ...worker.pipe(Option.as('cloudflare'), Option.toArray)];
                return {
                    ...((manifest !== undefined || Array.isReadonlyArrayNonEmpty(targets)) && {
                        projects: { [root]: { ...(publishable && { release: {} }), metadata: { ...(technologies.length > 0 && { technologies }), ...(manifest !== undefined && { platforms: platformsOf(root) }), ...(buildFiles.length > 0 && { buildFiles }) }, targets } },
                    }),
                    sources: Array.dedupe([
                        escapeGlob(file),
                        ...(manifest === undefined ? [] : [escapeGlob(posix.join(root, TSCONFIG)), ...closureSources(root)]),
                        escapeGlob(cloudflare),
                        ...(catalogDigest === undefined ? [] : catalogFiles.map(escapeGlob)),
                        ...stylelint.sources,
                        ...Option.toArray(worker).flatMap(({ sources }) => sources.map(escapeGlob)),
                        ...Option.toArray(harness).flatMap(({ loaded }) => loaded.map(escapeGlob)),
                    ]),
                    listings: Option.toArray(harnessEntry).map((entry) => escapeGlob(posix.join(root, entry))),
                    installed: Array.dedupe([...Option.toArray(worker).flatMap(Struct.get('installed')), ...stylelint.installed, ...Array.fromNullishOr(publint)]),
                };
            }),
        };
        return (file: string) => {
            const root = posix.dirname(file);
            const kind = Match.value({ registered: owners.has(root), name: posix.basename(file), root, manifested: manifestRoots.has(root), foreign: manifestRoots.has(root) && isForeignRoot(root) }).pipe(
                Match.when({ registered: false }, () => 'unregistered' as const),
                Match.when({ name: TSCONFIG, foreign: true }, () => 'foreignTsconfig' as const),
                Match.when({ name: TSCONFIG }, () => 'tsconfig' as const),
                Match.when({ name: 'project.json', manifested: true }, () => 'manifestedProject' as const),
                Match.when({ root: '.', name: MANIFEST }, () => 'rootManifest' as const),
                Match.orElse(() => 'project' as const),
            );
            return handleNode[kind](file, root);
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
