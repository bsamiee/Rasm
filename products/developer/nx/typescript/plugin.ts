import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { escapeGlob, normalizePath, readJsonFile, type TargetConfiguration, type TargetDependencyConfig } from '@nx/devkit';
import { hashFile, hashObject, isRelativePath, type PackageJson } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import type { API, ParsedCommandLine } from '@typescript/native/async';
import { Array, Cause, Effect, FileSystem, Function, Match, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'package.json';
const TSCONFIG = 'tsconfig.json';
const SCRIPTS = '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}';
const WORKSPACE_SOURCES = '**/*.{ts,mts,cts,js,mjs,cjs,json}';
const STYLESHEETS = '**/*.css';
const THEME_CONFIG = 'theme.config.ts';
const OXLINT_GLOB = '**/{.oxlintrc.json,.oxlintrc.jsonc,oxlint.config.ts,oxlint.config.mts}';
const DARWIN_RUNTIME = /\b(?:xcrun|xcodebuild|swift|sw_vers)\b/u;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    compiler: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('typescript'))),
    oxlintConfig: Schema.optionalKey(Schema.NonEmptyString),
    stylelintConfig: Schema.optionalKey(Schema.NonEmptyString),
    knipConfig: Schema.optionalKey(Schema.NonEmptyString),
    jscpdConfig: Schema.optionalKey(Schema.NonEmptyString),
    supported: Schema.optionalKey(Schema.Struct({ package: Schema.NonEmptyString, file: Schema.NonEmptyString, path: Schema.Array(Schema.String) })),
});

const KnipPlugins = Schema.Struct({
    Plugins: Schema.Record(
        Schema.String,
        Schema.Struct({
            config: Schema.Union([Schema.Array(Schema.String), Schema.declare(Predicate.isFunction)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            isRootOnly: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        }),
    ),
});

const JscpdJson = Schema.fromJsonString(
    Schema.Struct({
        pattern: Schema.String.pipe(Schema.NullOr, Schema.optionalKey),
        ignore: Schema.Array(Schema.String).pipe(Schema.optionalKey),
    }),
);

const TsconfigJson = Schema.Struct({
    extends: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])),
    files: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
    include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
});

const JsPlugins = Schema.Struct({
    jsPlugins: Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
});

const Oxlintrc = Schema.Struct({
    ...JsPlugins.fields,
    extends: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
    overrides: JsPlugins.pipe(Schema.Array, Schema.optionalKey),
    options: Schema.Struct({
        denyWarnings: Schema.optionalKey(Schema.Boolean),
        maxWarnings: Schema.optionalKey(Schema.Finite),
    }).pipe(Schema.optionalKey),
});

const StylelintConfig = Schema.Struct({
    extends: Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.Unknown), Schema.Array(Schema.Unknown)]).pipe(Schema.optionalKey),
    plugins: Schema.Array(Schema.Unknown).pipe(Schema.optionalKey),
});

const ManifestTargets = Schema.Struct({
    nx: Schema.optionalKey(
        Schema.Struct({
            targets: Schema.optionalKey(
                Schema.Record(
                    Schema.String,
                    Schema.Struct({
                        inputs: Schema.Array(Schema.Unknown).pipe(Schema.optionalKey),
                    }),
                ),
            ),
        }),
    ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeTsconfigJson = Schema.decodeUnknownOption(TsconfigJson);
const decodeStylelintConfig = Schema.decodeUnknownEffect(StylelintConfig);
const decodeOxlintrc = Schema.decodeUnknownEffect(Oxlintrc);
const decodeDependencies = Schema.decodeOption(NxWorkspace.Dependencies);
const decodeKnipPlugins = Schema.decodeUnknownEffect(KnipPlugins);
const decodeManifestTargets = Schema.decodeUnknownOption(ManifestTargets);

const classifyNode = Match.type<{ readonly registered: boolean; readonly name: string; readonly root: string; readonly manifested: boolean; readonly foreign: boolean }>().pipe(
    Match.when({ registered: false }, () => 'unregistered' as const),
    Match.when({ name: TSCONFIG, foreign: true }, () => 'foreignTsconfig' as const),
    Match.when({ name: TSCONFIG }, () => 'tsconfig' as const),
    Match.when({ name: 'project.json', manifested: true }, () => 'manifestedProject' as const),
    Match.when({ root: '.', name: MANIFEST }, () => 'rootManifest' as const),
    Match.orElse(() => 'project' as const),
);

const executableFiles = Schema.decodeUnknownOption(Schema.Array(Schema.String));
const isPublishable = (manifest: Partial<PackageJson>): boolean => manifest.version !== undefined && manifest.private !== true;

const walkEffect = <E, R>(pending: readonly string[], next: (at: string) => Effect.Effect<readonly string[], E, R>, seen: ReadonlySet<string>): Effect.Effect<ReadonlySet<string>, E, R> =>
    Array.match(Array.dedupe(pending.filter((at) => !seen.has(at))), {
        onEmpty: () => Effect.succeed(seen),
        onNonEmpty: (fresh) => Effect.forEach(fresh, next, { concurrency: 'unbounded' }).pipe(Effect.flatMap((nexts) => walkEffect(nexts.flat(), next, new Set([...seen, ...fresh])))),
    });

const CHECKED = {
    typescript: 'TypeScript types',
    oxlint: 'Oxlint rules',
    knip: 'workspace knip analysis',
    publint: 'the packed tarball against package.json with publint',
    stylelint: 'project stylesheets with Stylelint',
    jscpd: 'duplicated code jscpd selects',
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/{${TSCONFIG},${MANIFEST},project.json}`,
    versionActions: '@nx/js/src/release/version-actions',
    options: Options,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, isProject, relativize, glob, executor, nxExecutor, targetName, resolveOutput } = context;
        const [{ detectPackageManager, getPackageManagerCommand }, { findProjectForPath, getCatalogManager, getLockFileName }] = yield* Effect.all([Effect.promise(() => import('@nx/devkit')), Effect.promise(() => import('@nx/devkit/internal'))], {
            concurrency: 'unbounded',
        });
        const manager = detectPackageManager(workspaceRoot);
        const managerCommands = getPackageManagerCommand(manager, workspaceRoot);
        const row = {
            pnpm: { lock: [['dedupe']], pending: [], prune: ['store', 'prune'] },
            npm: { lock: [['install'], ['dedupe']], pending: [['rebuild']], prune: ['cache', 'verify'] },
            yarn: { lock: [['install'], ['dedupe']], pending: [], prune: ['cache', 'clean'] },
            bun: { lock: [['install'], ['dedupe']], pending: [['install', '--force', '--frozen-lockfile']], prune: ['pm', 'cache', 'rm'] },
        }[manager];
        const publishWords = `${managerCommands.publishArgv('{args.file}', undefined, 'registry', '{args.distTag}').command} publish`;
        const help = (words: string, ...args: readonly string[]) => Plugin.help(`${context.exec()} ${words} --help`, ...args);
        const checkRows = (
            parts: readonly {
                readonly tool: keyof typeof CHECKED;
                readonly options: Record.ReadonlyRecord<string, unknown>;
                readonly dependsOn?: NonNullable<TargetConfiguration['dependsOn']>;
                readonly inputs: NonNullable<TargetConfiguration['inputs']>;
                readonly target?: Pick<TargetConfiguration, 'outputs' | 'syncGenerators'>;
                readonly help: ReturnType<typeof Plugin.help>;
            }[],
            tool?: string,
        ) =>
            Array.match(parts, {
                onEmpty: () => [],
                onNonEmpty: (held) => [
                    {
                        verb: 'check',
                        ...(tool !== undefined && { tool }),
                        target: {
                            executor: executor('check'),
                            options: Record.fromEntries(held.flatMap(({ options }) => Record.toEntries(options))),
                            dependsOn: Array.dedupe(held.flatMap(({ dependsOn = [] }) => dependsOn)),
                            cache: true,
                            inputs: NxWorkspace.joinInputs(held.flatMap(Struct.get('inputs'))),
                            ...held.find(({ target }) => target !== undefined)?.target,
                            metadata: {
                                technologies: held.map(Struct.get('tool')),
                                description: `Checks ${new Intl.ListFormat('en', { type: 'conjunction' }).format(held.map(({ tool: checked }) => CHECKED[checked]))}`,
                                help: Array.headNonEmpty(held).help,
                            },
                        } satisfies TargetConfiguration,
                    },
                ],
            });
        const base = join(workspaceRoot, MANIFEST);
        const owners = new Map(
            new Set(context.configFiles.values().map(posix.dirname))
                .values()
                .filter((root) => (root === '.' ? context.configFiles.includes(MANIFEST) : isProject(root)))
                .map((root) => [root, root] as const),
        );
        const tsRoots = new Set(context.configFiles.filter((file) => posix.basename(file) === TSCONFIG && owners.has(posix.dirname(file))).map(posix.dirname));
        const manifestFiles = context.configFiles.filter((file) => posix.basename(file) === MANIFEST && owners.has(posix.dirname(file)));
        const rootMissed = missed.includes(MANIFEST);
        const manifests = new Map<string, Partial<PackageJson> & { readonly os?: readonly string[] }>();
        const manifestOf = (root: string) => manifests.getOrInsertComputed(root, (at) => readJsonFile(join(workspaceRoot, at, MANIFEST)));
        const packageEntries = manifestFiles.flatMap((file) => {
            const root = posix.dirname(file);
            return root === '.' ? [] : [{ file, root, manifest: manifestOf(root) }];
        });
        const rootByPackageName = new Map(packageEntries.flatMap(({ root, manifest }) => (manifest.name === undefined ? [] : [[manifest.name, root] as const])));
        const dependentsByRoot = Map.groupBy(
            packageEntries.flatMap(({ root, manifest }) =>
                Option.toArray(decodeDependencies(manifest))
                    .flatMap((deps) => NxWorkspace.Dependencies.names(deps, ['dependencies', 'devDependencies']))
                    .flatMap((dep) => Array.fromNullishOr(rootByPackageName.get(dep)).map((targetRoot) => ({ targetRoot, root }))),
            ),
            Struct.get('targetRoot'),
        );
        const darwinSeeds = packageEntries.flatMap(({ root, manifest }) =>
            Option.exists(decodeManifestTargets(manifest), ({ nx }) =>
                Record.values(nx?.targets ?? {}).some(({ inputs = [] }) =>
                    inputs.some((entry) => (Predicate.isString(entry) ? entry === 'xcode' || entry === 'Package.swift' || entry.endsWith('/Package.swift') : Predicate.isReadonlyObject(entry) && Predicate.isString(entry['runtime']) && DARWIN_RUNTIME.test(entry['runtime']))),
                ),
            )
                ? [root]
                : [],
        );
        const darwinRoots = yield* walkEffect(darwinSeeds, (at) => Effect.succeed((dependentsByRoot.get(at) ?? []).map(Struct.get('root'))), new Set());
        const darwinSources = darwinSeeds.map((at) => escapeGlob(posix.join(at, MANIFEST)));
        const platformsOf = (root: string) => {
            const { os = [] } = manifestOf(root);
            const allowed = os.filter((system) => !system.startsWith('!'));
            return NxWorkspace.Platform.literals.filter((system) => (system === 'darwin' || !darwinRoots.has(root)) && !os.includes(`!${system}`) && (allowed.length === 0 || allowed.includes(system)));
        };
        const isForeignRoot = (root: string): boolean => !platformsOf(root).some((system) => system === platform);
        const missedTsconfigs = Array.dedupe([...missed.filter((file) => posix.basename(file) === TSCONFIG && owners.has(posix.dirname(file))), ...(rootMissed && tsRoots.has('.') ? [TSCONFIG] : [])]);
        const namedInputs = context.nxJsonConfiguration.namedInputs ?? {};
        const upstreamManifest = 'manifest' in namedInputs ? '^manifest' : `^{projectRoot}/${MANIFEST}`;
        const programs = yield* Array.match(missedTsconfigs, {
            onEmpty: () => Effect.succeed(Record.empty<string, never>()),
            onNonEmpty: Effect.fnUntraced(function* (configs: Array.NonEmptyReadonlyArray<string>) {
                const unopened = (cause: unknown) => new Cause.UnknownError(cause, `${context.options.compiler}/async opens no snapshot of ${workspaceRoot}`);
                const load: (specifier: `${string}/async`) => { readonly API: typeof API } = createRequire(resolve(workspaceRoot, Array.headNonEmpty(configs)));
                const native = yield* Effect.try({ try: () => load(`${context.options.compiler}/async`), catch: unopened });
                const api = yield* Effect.acquireRelease(Effect.try({ try: () => new native.API({ cwd: workspaceRoot }), catch: unopened }), (instance) => Effect.promise(() => instance.close()).pipe(Effect.ignore));
                const fs = yield* FileSystem.FileSystem;
                const parsedConfigs = new Map<string, Promise<ParsedCommandLine>>();
                const parsedConfig = (file: string) => parsedConfigs.getOrInsertComputed(file, (at) => api.parseConfigFile(at));
                const following = (at: string): Effect.Effect<readonly string[], Cause.UnknownError> =>
                    existsSync(at)
                        ? Effect.tryPromise({ try: () => parsedConfig(at), catch: unopened }).pipe(Effect.map(({ projectReferences = [] }) => projectReferences.map((reference) => (extname(reference.path) === '.json' ? reference.path : join(reference.path, TSCONFIG)))))
                        : Effect.succeed(Array.empty<string>());
                const reads = Record.fromEntries(
                    yield* Effect.forEach(
                        configs,
                        Effect.fnUntraced(function* (config) {
                            const result = yield* Effect.gen(function* () {
                                const file = resolve(workspaceRoot, config);
                                const { fileNames } = yield* Effect.tryPromise({ try: () => parsedConfig(file), catch: unopened });
                                const local = yield* walkEffect([file], (at) => following(at).pipe(Effect.map((refs) => refs.filter((held) => findProjectForPath(relativize(held), owners) === posix.dirname(config)))), new Set());
                                const references = (yield* Effect.forEach([...local], (at) => (at === file && Array.isReadonlyArrayEmpty(fileNames) ? Effect.succeed(Array.empty<string>()) : following(at)), { concurrency: 'unbounded' })).flat();
                                return { config, local, external: (yield* walkEffect(references, following, local)).difference(local) };
                            }).pipe(
                                Effect.mapError((cause) => (Cause.isUnknownError(cause) ? cause : new Cause.UnknownError(cause, `${config} does not parse as a tsconfig`))),
                                Effect.result,
                            );
                            return [config, result] as const;
                        }),
                        { concurrency: 'unbounded' },
                    ),
                );
                const present = yield* Effect.filter(Array.dedupe(Array.getSuccesses(Record.values(reads)).flatMap(({ local, external }) => [...local, ...external])), (at) => fs.exists(at), { concurrency: 'unbounded' });
                const snapshot = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => api.createSnapshot({ openProjects: present }), catch: unopened }), (instance) => Effect.promise(() => instance.dispose()).pipe(Effect.ignore));
                const opened = new Map(
                    yield* Effect.forEach(
                        present,
                        Effect.fnUntraced(function* (file) {
                            const configured = snapshot.getConfiguredProject(file);
                            return configured === undefined
                                ? undefined
                                : yield* Effect.tryPromise({
                                      try: () => Promise.all([configured.program.getConfigFileNames(), configured.program.getSourceFileNames(), api.getTsBuildInfoEmitOutputFilePath({ ...configured.parsedCommandLine.options, build: Array.isReadonlyArrayNonEmpty(configured.parsedCommandLine.projectReferences ?? []) })]),
                                      catch: unopened,
                                  }).pipe(Effect.map(([chain, loaded, buildInfoPath]) => [file, { file, parsedCommandLine: configured.parsedCommandLine, chain, loaded, buildInfo: Array.fromNullishOr(buildInfoPath) }] as const));
                        }),
                        { concurrency: 'unbounded' },
                    ).pipe(Effect.map(Array.filter(Predicate.isNotUndefined))),
                );
                const listed = Array.dedupe([...opened.values()].flatMap<string>(({ parsedCommandLine, chain, loaded }) => [...chain, ...parsedCommandLine.fileNames, ...loaded]))
                    .map(relativize)
                    .filter(NxWorkspace.isWorkspacePath);
                const listedDirs = Array.dedupe(
                    listed.map((at) => {
                        const dir = posix.dirname(at);
                        return dir === '.' ? '*' : posix.join(escapeGlob(dir), '*');
                    }),
                );
                const tracked = new Set(Array.isReadonlyArrayNonEmpty(listedDirs) ? (yield* glob(listedDirs)).flat() : []);
                const members = (held: ReadonlySet<string>) => [...held].flatMap((at) => Array.fromNullishOr(opened.get(at)));
                return Record.map(
                    reads,
                    Result.map((reached) => {
                        const owner = posix.dirname(reached.config);
                        const home = resolve(workspaceRoot, owner);
                        const local = members(reached.local);
                        const external = members(reached.external);
                        const holding = local.filter(({ parsedCommandLine }) => parsedCommandLine.fileNames.length > 0);
                        const own = local.filter(({ file }) => file === resolve(workspaceRoot, reached.config));
                        const checked = own.filter(({ parsedCommandLine: { fileNames, projectReferences = [] } }) => fileNames.length > 0 || holding.length + projectReferences.length === 0);
                        const declared = new Set<string>(external.flatMap(({ parsedCommandLine }) => parsedCommandLine.fileNames).filter((at) => !/\.(?:d\.[cm]?ts|json)$/u.test(at)));
                        const raws = local.map(({ file, parsedCommandLine: { raw, options } }) => ({ from: relativize(dirname(file)), scripts: options.allowJs === true, ...decodeTsconfigJson(raw).pipe(Option.getOrElse(() => TsconfigJson.make({}))) }));
                        const placed = holding.map(({ file, loaded, buildInfo, parsedCommandLine: { options } }) => {
                            const offset = options.outDir === undefined || options.rootDir === undefined ? '.' : relative(options.rootDir, dirname(file));
                            const emitBase = join(options.outDir ?? dirname(file), NxWorkspace.isContained(offset) ? offset : '.');
                            const scripts = options.emitDeclarationOnly === true ? [] : [join(emitBase, `**/*.{js,cjs,mjs,jsx}${options.sourceMap === true ? '{,.map}' : ''}`), ...(loaded.some((at) => extname(at) === '.json') ? [join(emitBase, '**/*.json')] : [])];
                            const declarations = options.declaration === true || options.composite === true ? [join(options.declarationDir ?? emitBase, `**/*.{d.ts,d.cts,d.mts}${options.declarationMap === true ? '{,.map}' : ''}`)] : [];
                            const emitted = options.noEmit === true ? [] : [...scripts, ...declarations].map(relativize);
                            const informed = buildInfo.map(relativize);
                            return { emitted, informed, cleared: Array.isReadonlyArrayEmpty(emitted) || [emitBase, options.declarationDir ?? emitBase].some((at) => NxWorkspace.isContained(relative(at, dirname(file)))) ? [] : emitted };
                        });
                        const read = new Set([...[...local, ...external].flatMap(({ chain }) => chain), ...holding.flatMap<string>(({ parsedCommandLine, loaded }) => [...parsedCommandLine.fileNames, ...loaded.filter((at) => !declared.has(at))])].map(relativize));
                        const sources = listed.filter((at) => read.has(at));
                        const ignored = sources.filter((at) => !tracked.has(at) && (findProjectForPath(at, owners) ?? owner) === owner);
                        const owned = Array.dedupe([posix.join(owner, MANIFEST), ...sources]);
                        const specifiers = raws.flatMap((tsconfig) => Array.ensure(tsconfig.extends ?? [])).filter((spec) => !isRelativePath(spec) && !isAbsolute(spec));
                        return {
                            sources: [
                                ...owned,
                                ...[...own.map(Struct.get('file')), ...reached.local.union(reached.external).difference(opened)].map(relativize),
                                ...raws.flatMap(({ from, scripts, files, include = files === undefined ? ['**/*'] : [] }) =>
                                    include
                                        .map((pattern) => posix.join(from, pattern))
                                        .map((at) => (/[.*?]/u.test(posix.basename(at)) ? at : posix.join(at, '**/*')))
                                        .map((at) => (posix.extname(at) === '' ? `${at}.{ts,tsx,mts,cts${scripts ? ',js,jsx,mjs,cjs' : ''}}` : at)),
                                ),
                            ],
                            commands: (checked.length > 0 ? checked : holding).map(({ file, parsedCommandLine: { projectReferences = [] } }): Array.NonEmptyReadonlyArray<string> => {
                                const named = normalizePath(relative(home, file));
                                const built = projectReferences.length > 0;
                                return ['tsc', ...(built ? ['--build'] : []), ...(named === TSCONFIG ? [] : [...(built ? [] : ['-p']), named])];
                            }),
                            outputs: Array.dedupe(placed.flatMap(Struct.get('emitted'))),
                            informed: Array.dedupe(placed.flatMap(Struct.get('informed'))),
                            cleared: Array.dedupe(placed.flatMap(Struct.get('cleared'))),
                            inputs: [...owned.map((at) => (ignored.includes(at) ? { fileset: NxWorkspace.fileset(at), includeIgnored: true } : NxWorkspace.fileset(at))), upstreamManifest, { dependentTasksOutputFiles: '**/*.{d.ts,d.cts,d.mts}', transitive: true }],
                            installed: [...(specifiers.length > 0 ? NxWorkspace.findPackages({ workspaceRoot, file: reached.config, specifiers, loaded: [] }).installed : []), ...ignored.map((at) => join(workspaceRoot, at))],
                        };
                    }),
                );
            }, Effect.scoped),
        });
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
                const at = join(workspaceRoot, config);
                const loadedConfig = yield* Effect.tryPromise({
                    try: (): Promise<{ readonly default: unknown }> => import(new URL(`?cache=${hashFile(at)}`, pathToFileURL(at)).href),
                    catch: (cause) => new Cause.UnknownError(cause, `${config} does not parse as a stylelint configuration`),
                }).pipe(Effect.map(Struct.get('default')), Effect.flatMap(decodeStylelintConfig));
                const configSpecifiers = [...Array.ensure(loadedConfig.extends ?? []), ...(loadedConfig.plugins ?? [])].filter(Predicate.isString);
                const graph = NxWorkspace.imports({ workspaceRoot, file: config, specifiers: ['stylelint', ...configSpecifiers] });
                return {
                    config,
                    staticInputs: [NxWorkspace.fileset(config), ...graph.static.workspace.map(({ root }) => NxWorkspace.fileset(root, WORKSPACE_SOURCES))],
                    staticSources: [config, ...graph.static.workspace.map(({ root }) => posix.join(escapeGlob(root), WORKSPACE_SOURCES))],
                    staticExternal: Array.dedupe(['stylelint', ...graph.static.packages]),
                    dynamic: graph.dynamic,
                    installed: Array.dedupe([manifest, ...graph.static.installed, ...graph.dynamic.flatMap(Struct.get('installed'))]),
                    help: help('stylelint', '--fix'),
                };
            }),
        ).pipe(Effect.transposeOption);
        const unowned = Option.getOrElse(scanned, Array.empty).flat();
        const heads = Option.getOrElse(discovered, Array.empty).flat();
        const chain = (
            config: string,
            inline: unknown,
            seen: ReadonlySet<string>,
        ): Effect.Effect<
            readonly (Pick<ReturnType<typeof NxWorkspace.imports>['static'], 'packages' | 'installed'> & { readonly files: readonly string[]; readonly workspace: readonly string[]; readonly denyWarnings?: boolean | undefined; readonly maxWarnings?: number | undefined })[],
            Cause.UnknownError | Schema.SchemaError
        > =>
            Effect.gen(function* () {
                const at = join(workspaceRoot, config);
                const unparsed = (cause: unknown) => new Cause.UnknownError(cause, `${config} does not parse as an oxlint configuration`);
                const opened = /\.jsonc?$/u.test(config)
                    ? Effect.try({ try: (): unknown => readJsonFile(at), catch: unparsed })
                    : Effect.map(Effect.tryPromise({ try: (): Promise<{ readonly default: unknown }> => import(new URL(`?cache=${hashFile(at)}`, pathToFileURL(at)).href), catch: unparsed }), Struct.get('default'));
                const { extends: bases = [], jsPlugins, overrides = [], options } = yield* decodeOxlintrc(inline === undefined ? yield* opened : inline);
                const folder = posix.dirname(config);
                const [local, named] = Array.partition(
                    [jsPlugins, ...overrides.map(Struct.get('jsPlugins'))].flatMap((plugins) => plugins ?? []),
                    (jsPlugin) => {
                        const specifier = Predicate.isString(jsPlugin) ? jsPlugin : jsPlugin.specifier;
                        return isRelativePath(specifier) ? Result.succeed(posix.join(folder, specifier)) : Result.fail(specifier);
                    },
                );
                const { workspace, packages, installed } = NxWorkspace.imports({ workspaceRoot, file: config, specifiers: named }).static;
                const below = yield* Effect.forEach(
                    bases.toReversed().filter((extended) => !Predicate.isString(extended) || !seen.has(posix.join(folder, extended))),
                    (extended) => (Predicate.isString(extended) ? chain(posix.join(folder, extended), undefined, seen.union(new Set([posix.join(folder, extended)]))) : chain(config, extended, seen)),
                );
                return [{ files: inline === undefined ? [config, ...local] : local, workspace: workspace.map(Struct.get('root')), packages, installed, denyWarnings: options?.denyWarnings, maxWarnings: options?.maxWarnings }, ...below.flat()];
            });
        const governing = yield* Effect.forEach(heads, (config) =>
            chain(config, undefined, new Set([config])).pipe(
                Effect.map((links) => ({
                    config,
                    files: Array.dedupe(links.flatMap(Struct.get('files'))),
                    workspace: Array.dedupe(links.flatMap(Struct.get('workspace'))),
                    packages: Array.dedupe(links.flatMap(Struct.get('packages'))),
                    installed: Array.dedupe(links.flatMap(Struct.get('installed'))),
                    denyWarnings: links.find((entry) => entry.denyWarnings !== undefined)?.denyWarnings,
                    maxWarnings: links.find((entry) => entry.maxWarnings !== undefined)?.maxWarnings,
                })),
            ),
        );
        const catalogManager = getCatalogManager(workspaceRoot);
        const catalogFiles = catalogManager?.getCatalogDefinitionFilePaths() ?? [];
        const catalogDefinitions = catalogManager?.getCatalogDefinitions(workspaceRoot) ?? null;
        const compilerDeps = [context.options.compiler, ...Array.fromNullishOr(context.options.supported?.package)];
        const manifestRoots = new Set(manifestFiles.map(posix.dirname));
        const descendants = Map.groupBy(
            owners.keys().flatMap((child) => NxWorkspace.ancestors(child).map((parent) => ({ child, parent }))),
            Struct.get('parent'),
        );
        const execWords = context.execWords();
        const emptyStylelint = { check: Option.none(), fix: Option.none(), sources: Array.empty<string>(), installed: Array.empty<string>() };
        const stylelintTargets = (root: string) =>
            Option.match(root !== '.' && cssRoots.has(root) ? stylelintData : Option.none(), {
                onNone: () => ({ ...emptyStylelint, sources: Option.isSome(stylelintData) && root !== '.' ? [posix.join(escapeGlob(root), STYLESHEETS)] : Array.empty<string>() }),
                onSome: (stylelint) => {
                    const { config, staticInputs, staticSources, staticExternal, dynamic, installed } = stylelint;
                    const nested = (descendants.get(root) ?? []).map(({ child }) => posix.relative(root, child));
                    const themeConfig = posix.join(root, THEME_CONFIG);
                    const hasThemeConfig = existsSync(join(workspaceRoot, themeConfig));
                    const manifest = manifestRoots.has(root) ? manifestOf(root) : undefined;
                    const declared = new Set([...Array.fromNullishOr(manifest?.name), ...(manifest === undefined ? [] : decodeDependencies(manifest).pipe(Option.map(NxWorkspace.Dependencies.names), Option.getOrElse(Array.empty)))]);
                    const matched = dynamic.filter(({ name }) => declared.has(name));
                    const extra = hasThemeConfig ? NxWorkspace.imports({ workspaceRoot, file: themeConfig }).static : { workspace: matched.flatMap(Struct.get('workspace')), packages: matched.flatMap(Struct.get('packages')), installed: matched.flatMap(Struct.get('installed')) };
                    const extraRoots = Array.dedupe(extra.workspace.map(Struct.get('root')));
                    const inputs = NxWorkspace.joinInputs([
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
                        check: Option.some({ tool: 'stylelint' as const, options: { stylelint: { command: [...baseArgs, STYLESHEETS], cwd: root, env } }, inputs, help: stylelint.help }),
                        fix: Option.some({
                            verb: 'fix',
                            merge: true,
                            technology: 'stylelint',
                            target: {
                                executor: nxExecutor('run'),
                                options: { commands: [{ command: [...execWords, ...baseArgs, '--fix', STYLESHEETS], cwd: root, env }] },
                                inputs,
                                metadata: { description: 'Applies Stylelint fixes to project stylesheets', help: stylelint.help },
                            } satisfies TargetConfiguration,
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
                        const nestedProjectRoots = root === '.' ? [] : (descendants.get(root) ?? []).map(Struct.get('child')).filter((child) => tsRoots.has(child));
                        const configFiles = Array.dedupe(held.flatMap(Struct.get('files')));
                        const workspace = Array.dedupe(held.flatMap(Struct.get('workspace')));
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
                                { externalDependencies: Array.dedupe(['oxlint', ...backends, ...held.flatMap(Struct.get('packages'))]) },
                            ],
                            sources: [...configFiles, ...workspace.map((at) => posix.join(escapeGlob(at), WORKSPACE_SOURCES))],
                            installed: [manifest, ...Array.dedupe(held.flatMap(Struct.get('installed')))],
                            help: help('oxlint', '--type-check'),
                        };
                    },
                );
        });
        const packInputs = ['default', upstreamManifest, ...('version' in namedInputs ? ['^version'] : []), { dependentTasksOutputFiles: '**/*' }];
        const packFolder = (root: string) => (context.options.outputPath === undefined ? root : resolveOutput(context.options.outputPath, root));
        const publintPart = (root: string) => ({
            tool: 'publint' as const,
            options: { publint: { tarballs: packFolder(root) } },
            dependsOn: [targetName('pack')],
            inputs: [{ dependentTasksOutputFiles: '**/*.tgz' }, { externalDependencies: ['publint'] }],
            help: help('publint run', '--level', 'warning'),
        });
        const synced = NxWorkspace.findManifest('@nx/js', base) === undefined ? {} : { syncGenerators: ['@nx/js:typescript-sync'] };
        const dependsOnFor = (generated: string | TargetDependencyConfig = `^${targetName('codegen')}`): (string | TargetDependencyConfig)[] => ['...', targetName('codegen'), targetName('typegen'), generated, `^${targetName('typegen')}`, `^${targetName('build')}`];
        const tscPart = ({ commands, inputs, informed }: { readonly commands: readonly Array.NonEmptyReadonlyArray<string>[]; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly informed: readonly string[] }, dependsOn: NonNullable<TargetConfiguration['dependsOn']>) => ({
            tool: 'typescript' as const,
            options: { tsc: { commands } },
            dependsOn,
            inputs: [...inputs, { externalDependencies: [...compilerDeps] }],
            target: { ...(informed.length > 0 && { outputs: informed.map((at) => NxWorkspace.fileset(at)) }), ...synced },
            help: help('tsc', '--extendedDiagnostics'),
        });
        const handleNode = {
            unregistered: (file: string, root: string) => Effect.succeed(context.unregistered(root, [escapeGlob(file)])),
            foreignTsconfig: (file: string, root: string) => Effect.succeed({ sources: Array.dedupe([escapeGlob(file), escapeGlob(posix.join(root, MANIFEST)), ...darwinSources]) }),
            tsconfig: Effect.fnUntraced(function* (file: string, root: string) {
                const program = yield* Effect.fromNullishOr(programs[file]).pipe(Effect.flatMap(Effect.fromResult));
                const activeSub = root !== '.' && program.commands.length > 0;
                const emitting = program.outputs.length > 0;
                const hybrid = emitting && NxWorkspace.hasConfig(join(workspaceRoot, root), 'vite');
                const published = root !== '.' && manifestRoots.has(root) && isPublishable(manifestOf(root));
                const publint = published ? NxWorkspace.findManifest('publint', join(workspaceRoot, root, MANIFEST)) : undefined;
                const linted = activeSub ? Option.flatMap(linter, (forProject) => forProject(root)) : Option.none();
                const stylelint = stylelintTargets(root);
                const dependsOn = dependsOnFor();
                const checkDependsOn = emitting ? [...dependsOn, targetName('build')] : dependsOn;
                const checked = Array.getSomes([
                    activeSub && !emitting ? Option.some(tscPart(program, dependsOn)) : Option.none(),
                    Option.map(linted, (data) => ({ tool: 'oxlint' as const, options: { oxlint: data.options }, dependsOn: checkDependsOn, inputs: [...program.inputs, ...data.inputs], help: data.help })),
                    Option.map(Option.fromUndefinedOr(publint), () => publintPart(root)),
                    Option.map(stylelint.check, (part) => ({ ...part, dependsOn: checkDependsOn })),
                ]);
                const build = {
                    executor: executor('build'),
                    options: { commands: program.commands, ...(program.cleared.length > 0 && { stale: program.cleared.map((at) => posix.relative(root, at)) }), cwd: root },
                };
                const targets = [
                    ...(emitting
                        ? [
                              {
                                  verb: 'build',
                                  merge: hybrid,
                                  technology: 'typescript',
                                  target: {
                                      ...(hybrid ? { executor: nxExecutor('run'), options: { commands: [build] } } : build),
                                      dependsOn,
                                      cache: true,
                                      inputs: NxWorkspace.joinInputs([...program.inputs, { externalDependencies: [...compilerDeps] }]),
                                      outputs: Array.dedupe([...program.outputs, ...program.informed]).map((at) => posix.join('{workspaceRoot}', at)),
                                      ...synced,
                                      metadata: {
                                          description: `${Array.isReadonlyArrayEmpty(program.cleared) ? 'Emits' : 'Removes earlier outputs, then emits'} JavaScript and declarations, type-checking every program it builds`,
                                          help: help('tsc', '--listEmittedFiles'),
                                      },
                                  } satisfies TargetConfiguration,
                              },
                          ]
                        : []),
                    ...(emitting && published ? [{ verb: 'pack', target: { dependsOn: ['...', targetName('build')] } satisfies TargetConfiguration }] : []),
                    ...checkRows(checked),
                    ...Option.toArray(linted).map((data) => {
                        const fix = { executor: '@nx/oxlint:lint', options: { fix: true, ...data.options } };
                        return {
                            verb: 'fix',
                            merge: Option.isSome(stylelint.fix),
                            technology: 'oxlint',
                            target: {
                                ...(Option.isSome(stylelint.fix) ? { executor: nxExecutor('run'), options: { commands: [fix] } } : fix),
                                dependsOn,
                                inputs: NxWorkspace.joinInputs([...program.inputs, ...data.inputs]),
                                metadata: { description: 'Applies oxlint fixes to files of the project folder', help: data.help },
                            } satisfies TargetConfiguration,
                        };
                    }),
                    ...Option.toArray(stylelint.fix),
                ];
                return {
                    ...(Array.isReadonlyArrayNonEmpty(targets) && { projects: { [root]: { ...(!manifestRoots.has(root) && { metadata: { technologies: ['typescript'] } }), targets } } }),
                    sources: Array.dedupe([
                        ...program.sources,
                        posix.join(escapeGlob(root), `**/{${MANIFEST},${TSCONFIG},project.json}`),
                        posix.join(escapeGlob(root), 'vite.config.{js,mjs,ts,cjs,mts,cts}'),
                        ...Option.toArray(linted).flatMap(Struct.get('sources')),
                        ...(context.options.oxlintConfig === undefined && Option.isSome(linted) ? [OXLINT_GLOB] : []),
                        ...stylelint.sources,
                    ]),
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
                                Option.map(({ pattern, ignore = [] }) => ({
                                    tool: 'jscpd' as const,
                                    options: { jscpd: { config } },
                                    inputs: [posix.join('{workspaceRoot}', pattern ?? '**/*'), ...ignore.map((ignored) => posix.join('!{workspaceRoot}', ignored)), NxWorkspace.fileset(config), { runtime: 'jscpd --version' }],
                                    help: Plugin.help('jscpd --help', '--min-lines', '5'),
                                })),
                            ),
                        ),
                });
                const foreign = packageEntries.flatMap(({ root, manifest }) => (manifest.name !== undefined && isForeignRoot(root) ? [`!${manifest.name}`] : []));
                const codegen = targetName('codegen');
                const generated = packageEntries.some(({ root, manifest }) => manifest.nx?.targets?.[codegen] !== undefined && !isForeignRoot(root)) ? { projects: ['*', ...foreign], target: codegen } : `^${codegen}`;
                const knip = yield* Option.fromUndefinedOr(NxWorkspace.findManifest('knip', base)).pipe(
                    Option.map((manifest) =>
                        Effect.tryPromise({
                            try: (): Promise<unknown> => import(new URL('dist/plugins.js', pathToFileURL(manifest)).href),
                            catch: (cause) => new Cause.UnknownError(cause, `${manifest} holds no knip plugin map at dist/plugins.js`),
                        }).pipe(
                            Effect.flatMap(decodeKnipPlugins),
                            Effect.map(({ Plugins }) => ({
                                tool: 'knip' as const,
                                options: { knip: { ...(context.options.knipConfig !== undefined && { config: context.options.knipConfig }), ...(foreign.length > 0 && { workspaces: foreign }) } },
                                dependsOn: [generated],
                                inputs: [
                                    posix.join('{workspaceRoot}', '**/*.{js,mjs,cjs,jsx,ts,tsx,mts,cts,json,jsonc,json5}'),
                                    ...Array.dedupe(Record.values(Plugins).flatMap(({ config, isRootOnly }) => (Predicate.isFunction(config) ? [] : config).map((at) => posix.join(isRootOnly ? '{workspaceRoot}' : '{workspaceRoot}/**', at)))),
                                    ...Array.fromNullishOr(context.options.knipConfig).map((config) => NxWorkspace.fileset(config)),
                                    NxWorkspace.fileset(getLockFileName(manager)),
                                    { externalDependencies: ['knip'] },
                                ],
                                help: help('knip', '--production'),
                                installed: [manifest],
                            })),
                        ),
                    ),
                    Effect.transposeOption,
                );
                const rootProgram = yield* Option.fromUndefinedOr(programs[TSCONFIG]).pipe(Option.map(Effect.fromResult), Effect.transposeOption);
                const rootOxlint = Option.flatMap(linter, (forProject) => forProject('.'));
                const prune: Array.NonEmptyReadonlyArray<string> = [manager, ...row.prune];
                const rootDependsOn = dependsOnFor(generated);
                const rootChecked = Array.getSomes([
                    Option.filter(rootProgram, ({ commands, outputs }) => commands.length > 0 && outputs.length === 0).pipe(Option.map((program) => ({ name: 'tsc', part: tscPart(program, rootDependsOn) }))),
                    Option.map(rootOxlint, (data) => ({ name: 'oxlint', part: { tool: 'oxlint' as const, options: { oxlint: data.options }, dependsOn: rootDependsOn, inputs: data.inputs, help: data.help } })),
                    Option.map(knip, (part) => ({ name: 'knip', part })),
                    Option.map(jscpd, (part) => ({ name: 'jscpd', part })),
                ]);
                const targets = [
                    ...rootChecked.flatMap(({ name, part }) => checkRows([part], name)),
                    ...Option.toArray(rootOxlint).map((data) => ({
                        verb: 'fix',
                        merge: true,
                        technology: 'oxlint',
                        target: {
                            executor: nxExecutor('run'),
                            options: { commands: [[...execWords, 'oxlint', ...Array.fromNullishOr(context.options.oxlintConfig).flatMap((config) => ['-c', config]), '--fix', ...unowned]], cwd: '.' },
                            dependsOn: rootDependsOn,
                            inputs: NxWorkspace.joinInputs(data.inputs),
                            metadata: { description: 'Applies oxlint fixes to files outside every other TypeScript project', help: data.help },
                        } satisfies TargetConfiguration,
                    })),
                    context.upgrade({
                        technology: manager,
                        options: {
                            commands: [
                                {
                                    executor: executor('upgrade'),
                                    options: {
                                        ...(context.options.supported !== undefined && { supported: context.options.supported }),
                                        lock: row.lock.map(Array.prepend(manager)),
                                        unscripted: [managerCommands.ignoreScriptsFlag ?? '--mode=skip-build'],
                                        pending: row.pending.map(Array.prepend(manager)),
                                    },
                                },
                            ],
                        },
                        inputs: [],
                        description: `Upgrades exact dependency pins and updates the ${manager} lockfile`,
                        help: `${context.exec()} nx run --help`,
                    }),
                ];
                return {
                    projects: {
                        '.': {
                            metadata: { technologies: ['typescript', manager] },
                            targets,
                            clean: {
                                cacheCommands: [prune],
                                metadata: {
                                    description: `Under configuration cache, removes ${manager} store packages no project hard-links, every package where installs clone files`,
                                    help: Plugin.help(`${prune.join(' ')} --help`),
                                },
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
                        ...Option.toArray(rootOxlint).flatMap(Struct.get('sources')),
                        ...(context.options.oxlintConfig === undefined ? oxlintManifest.pipe(Option.as(OXLINT_GLOB), Option.toArray) : [context.options.oxlintConfig]),
                        ...(Option.isSome(oxlintManifest) ? [`**/${TSCONFIG}`, SCRIPTS, ...members.map((at) => `!${posix.join(escapeGlob(at), '**')}`)] : []),
                    ]),
                    installed: Array.dedupe([...Option.toArray(knip).flatMap(Struct.get('installed')), ...Option.toArray(rootProgram).flatMap(Struct.get('installed')), ...Option.toArray(oxlintManifest), ...Option.toArray(stylelintData).flatMap(Struct.get('installed'))]),
                };
            }),
            project: Effect.fnUntraced(function* (file: string, root: string) {
                const manifest = manifestRoots.has(root) ? manifestOf(root) : undefined;
                const publishable = manifest !== undefined && isPublishable(manifest);
                const buildFiles = executableFiles(manifest?.publishConfig?.['executableFiles'])
                    .pipe(Option.getOrElse(Array.empty<string>))
                    .map((at) => posix.join(root, at));
                const platforms = manifest === undefined ? [] : platformsOf(root);
                const hasTs = tsRoots.has(root);
                const publint = publishable && !hasTs ? NxWorkspace.findManifest('publint', join(workspaceRoot, file)) : undefined;
                const stylelint = hasTs ? emptyStylelint : stylelintTargets(root);
                const cloudflare = posix.join(root, 'cloudflare.config.ts');
                const config = join(workspaceRoot, cloudflare);
                const worker = existsSync(config)
                    ? yield* Effect.tryPromise({
                          try: () => import('@cloudflare/config').then(({ loadConfig }) => loadConfig(config)),
                          catch: (cause) => new Cause.UnknownError(cause, `${cloudflare} does not load as a Cloudflare config`),
                      }).pipe(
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
                          )
                        : Option.none();
                const targets = [
                    ...(publishable
                        ? [
                              {
                                  verb: 'pack',
                                  release: true,
                                  technology: 'npm',
                                  target: {
                                      executor: executor('pack'),
                                      options: { outputPath: packFolder(root), ...Option.match(catalogDigest, { onNone: () => ({}), onSome: (digest) => ({ catalogDigest: digest }) }) },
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
                                  options: {
                                      commands: [`${publishWords} --tag {args.distTag} {args.file}`],
                                      preview: [`${publishWords} --dry-run --tag {args.distTag} {args.file}`],
                                      credentials: ['ACTIONS_ID_TOKEN_REQUEST_URL'],
                                  },
                                  description: 'Publishes the packed tarball to the registry under the dist-tag of the release version',
                                  help: `${publishWords} --help`,
                              }),
                          ]
                        : []),
                    ...checkRows(Array.getSomes([Option.map(Option.fromUndefinedOr(publint), () => publintPart(root)), stylelint.check])),
                    ...Option.toArray(stylelint.fix),
                    ...Option.toArray(worker).map(({ target }) => ({ verb: 'typegen', technology: 'cloudflare', target })),
                ];
                const technologies = [...(hasTs && manifest !== undefined ? ['typescript'] : []), ...(publishable ? ['npm'] : []), ...worker.pipe(Option.as('cloudflare'), Option.toArray)];
                return {
                    ...((manifest !== undefined || Array.isReadonlyArrayNonEmpty(targets)) && {
                        projects: {
                            [root]: {
                                ...(publishable && { release: {} }),
                                metadata: { ...(technologies.length > 0 && { technologies }), ...(platforms.length > 0 && { platforms }), ...(buildFiles.length > 0 && { buildFiles }) },
                                targets,
                            },
                        },
                    }),
                    sources: Array.dedupe([
                        escapeGlob(file),
                        ...(manifest === undefined ? [] : [escapeGlob(posix.join(root, TSCONFIG))]),
                        ...(darwinRoots.has(root) ? darwinSources : []),
                        escapeGlob(cloudflare),
                        ...(Option.isSome(catalogDigest) ? catalogFiles.map(escapeGlob) : []),
                        ...stylelint.sources,
                        ...Option.toArray(worker).flatMap(Struct.get('sources')).map(escapeGlob),
                    ]),
                    installed: Array.dedupe([...Option.toArray(worker).flatMap(Struct.get('installed')), ...stylelint.installed, ...Array.fromNullishOr(publint)]),
                };
            }),
        };
        return (file: string) => {
            const root = posix.dirname(file);
            return handleNode[classifyNode({ registered: owners.has(root), name: posix.basename(file), root, manifested: manifestRoots.has(root), foreign: manifestRoots.has(root) && isForeignRoot(root) })](file, root);
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
