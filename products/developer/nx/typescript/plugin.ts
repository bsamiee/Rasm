import { existsSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import type { loadConfig } from '@cloudflare/config';
import { detectPackageManager, escapeGlob, getPackageManagerCommand, normalizePath, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getCatalogManager, getLockFileName, hashFile, isRelativePath, type PackageJson } from '@nx/devkit/internal';
import { paths } from '@rasm/nx/paths';
import { createPlugin } from '@rasm/nx/plugin';
import type { API, ParsedCommandLine } from '@typescript/native/sync';
import { Array, Cause, Effect, FileSystem, HashSet, Match, Option, Order, Predicate, Record, Result, Schema, Stream, String, Struct } from 'effect';
import npa from 'npm-package-arg';
import { getRootTsConfigFileName } from 'nx/src/plugins/js/utils/typescript';

// --- [TYPES] ---------------------------------------------------------------------------

type PackageManifest = Partial<PackageJson> & {
    readonly os?: readonly string[];
    readonly jscpd?: unknown;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'package.json';
const TSCONFIG = 'tsconfig.json';
const CLOUDFLARE = 'cloudflare.config.ts';
const SCRIPTS = '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}';
const OXLINT_GLOB = '**/{.oxlintrc.json,.oxlintrc.jsonc,oxlint.config.ts,oxlint.config.mts}';
const JSCPD_FILES = ['.jscpd.json', '.config/jscpd.json', '.config/.jscpd.json'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.NonEmptyString),
        compiler: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('typescript'))),
        patches: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
        oxlintConfig: Schema.optionalKey(Schema.NonEmptyString),
        knipConfig: Schema.optionalKey(Schema.NonEmptyString),
        supported: Schema.Record(Schema.String, Schema.Struct({ package: Schema.String, file: Schema.String, path: Schema.Array(Schema.String) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        ...Struct.Record(
            ['buildTargetName', 'checkTargetName', 'fixTargetName', 'packTargetName', 'typegenTargetName', 'attachTargetName', 'cleanTargetName', 'checkTypescriptTargetName', 'checkJscpdTargetName', 'upgradeTargetName', 'upgradePnpmTargetName', 'upgradeNpmTargetName', 'upgradeYarnTargetName', 'upgradeBunTargetName'],
            Schema.optionalKey(Schema.NonEmptyString),
        ),
    }),
) {}

const PackageExports = Schema.fromJsonString(Schema.Struct({ exports: Schema.Struct({ '.': Schema.Struct({ import: Schema.String }) }) }));

const KnipPlugins = Schema.Struct({
    Plugins: Schema.Record(
        Schema.String,
        Schema.Struct({
            config: Schema.Union([Schema.Array(Schema.String), Schema.declare(Predicate.isFunction)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            isRootOnly: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        }),
    ),
});

const JscpdConfig = Schema.Struct({
    pattern: Schema.String.pipe(Schema.NullOr, Schema.optionalKey),
    ignore: Schema.Array(Schema.String).pipe(Schema.optionalKey),
});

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPublishable = (manifest: PackageManifest | undefined): boolean => manifest?.version !== undefined && manifest.private !== true;

const typedDependsOn = ({ targetName }: createPlugin<Options>): string[] => ['codegen{,--*}', '^codegen{,--*}', `${targetName('typegen')}{,--*}`, `^${targetName('typegen')}{,--*}`, `^${targetName('build')}{,--*}`];

const dedupeInputs = (inputs: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => {
    const [external, kept] = Array.partition(inputs, (entry) => (Predicate.isObject(entry) && 'externalDependencies' in entry && Array.isArray(entry.externalDependencies) ? Result.succeed(entry.externalDependencies) : Result.fail(entry)));
    return external.length > 0 ? [...Array.dedupe(kept), { externalDependencies: Array.dedupe(external.flat()) }] : Array.dedupe(kept);
};

const tscInputs = (program: { readonly sources: readonly string[]; readonly ignored: readonly string[] }, upstreamManifest: string): NonNullable<TargetConfiguration['inputs']> => [
    ...Array.difference(program.sources, Array.fromNullishOr(getRootTsConfigFileName())).map((at) => (program.ignored.includes(at) ? { fileset: posix.join('{workspaceRoot}', at), includeIgnored: true } : posix.join('{workspaceRoot}', at))),
    upstreamManifest,
    { dependentTasksOutputFiles: '**/*.{d.ts,d.cts,d.mts}', transitive: true },
];

const walk = (pending: readonly string[], next: (at: string) => readonly string[], seen: ReadonlySet<string>): ReadonlySet<string> => Array.match(Array.dedupe(pending.filter((at) => !seen.has(at))), { onEmpty: () => seen, onNonEmpty: (fresh) => walk(fresh.flatMap(next), next, new Set([...seen, ...fresh])) });

const readCloudflareTarget = (file: string, { workspaceRoot, exec, relativize }: createPlugin<Options>) => {
    const cfFile = posix.join(posix.dirname(file), CLOUDFLARE);
    const at = join(workspaceRoot, cfFile);
    const unresolved = (cause: unknown) => new Cause.UnknownError(cause, `${cfFile} resolves no @cloudflare/config through cf`);
    return Effect.when(
        Effect.gen(function* () {
            const owner = yield* Effect.try({ try: () => createRequire(at).resolve('cf/package.json'), catch: unresolved });
            const manifest = yield* Effect.try({ try: () => findPackageJSON('@cloudflare/config', owner), catch: unresolved }).pipe(Effect.flatMap(Effect.fromNullishOr));
            const { exports } = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(manifest)).pipe(Effect.flatMap(Schema.decodeEffect(PackageExports)));
            const cloudflare = yield* Effect.tryPromise({ try: (): Promise<{ readonly loadConfig: typeof loadConfig }> => import(pathToFileURL(join(dirname(manifest), exports['.'].import)).href), catch: unresolved });
            const { dependencies } = yield* Effect.tryPromise({ try: () => cloudflare.loadConfig(at), catch: (cause) => new Cause.UnknownError(cause, `${cfFile} does not load as a Cloudflare config`) });
            const sources = Array.dedupe([cfFile, ...[...dependencies].map(relativize)]).filter(paths.isContained);
            const typed = paths.findManifest('@cloudflare/workers-types', join(workspaceRoot, file)) !== undefined;
            return {
                sources,
                installed: [...Array.fromNullishOr(paths.findManifest('cf', at)), manifest],
                target: {
                    command: typed ? 'cf workers types --include-runtime=false' : 'cf workers types',
                    options: { cwd: posix.dirname(file) },
                    cache: true,
                    inputs: [...Array.cartesianWith(['{workspaceRoot}'], sources, posix.join), { externalDependencies: ['cf'] }],
                    outputs: ['{projectRoot}/.cloudflare/types'],
                    metadata: {
                        description: typed ? 'Generates Worker binding types, runtime types coming from @cloudflare/workers-types' : 'Generates Worker binding and runtime types',
                        help: { command: `${exec()} cf workers types --help`, example: { args: ['--mode', 'production'] } },
                    },
                } satisfies TargetConfiguration,
            };
        }),
        Effect.succeed(existsSync(at) && paths.findManifest('cf', join(workspaceRoot, file)) !== undefined),
    );
};

const makePublintTarget = ({ executor, targetName, exec }: createPlugin<Options>, packInputs: NonNullable<TargetConfiguration['inputs']>): TargetConfiguration => ({
    executor: executor('check'),
    options: { publint: true },
    dependsOn: ['codegen{,--*}', `${targetName('build')}{,--*}`],
    cache: true,
    inputs: dedupeInputs([...packInputs, { externalDependencies: ['publint'] }]),
    metadata: {
        description: 'Lints the tarball npm publish packs against its package.json, failing on a warning',
        help: { command: `${exec()} publint run --help`, example: { args: ['--level', 'warning'] } },
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/{${TSCONFIG},${MANIFEST},project.json}`,
    versionActions: '@nx/js/src/release/version-actions',
    options: Options,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, isProject, relativize, glob, executor, nxExecutor, targetName, resolveOutput } = context;
        const manager = detectPackageManager(workspaceRoot);
        const base = join(workspaceRoot, MANIFEST);
        const roots = new Set([...new Set(context.configFiles.map(posix.dirname))].filter((root) => (root === '.' ? context.configFiles.includes(MANIFEST) : isProject(root))));
        const tsRoots = new Set(context.configFiles.filter((file) => posix.basename(file) === TSCONFIG && roots.has(posix.dirname(file))).map(posix.dirname));
        const manifestFiles = context.configFiles.filter((file) => posix.basename(file) === MANIFEST && roots.has(posix.dirname(file)));
        const rootMissed = missed.includes(MANIFEST);
        const missedDirs = new Set(missed.map(posix.dirname));
        const manifests = new Map((rootMissed ? manifestFiles : manifestFiles.filter((file) => missedDirs.has(posix.dirname(file)))).map((file) => [posix.dirname(file), readJsonFile<PackageManifest>(join(workspaceRoot, file))] as const));
        const missedTsconfigs = Array.dedupe([...missed.filter((file) => posix.basename(file) === TSCONFIG && roots.has(posix.dirname(file))), ...(rootMissed && tsRoots.has('.') ? [TSCONFIG] : [])]);
        const programs = yield* Array.match(missedTsconfigs, {
            onEmpty: () => Effect.succeed(Record.empty<string, never>()),
            onNonEmpty: Effect.fnUntraced(function* (configs: Array.NonEmptyReadonlyArray<string>) {
                const unopened = (cause: unknown) => new Cause.UnknownError(cause, `${context.options.compiler}/sync opens no snapshot of ${workspaceRoot}`);
                const load: (specifier: `${string}/sync`) => { readonly API: typeof API } = createRequire(resolve(workspaceRoot, Array.headNonEmpty(configs)));
                const native = yield* Effect.try({ try: () => load(`${context.options.compiler}/sync`), catch: unopened });
                const api = yield* Effect.acquireDisposable(Effect.sync(() => new native.API({ cwd: workspaceRoot })));
                const fs = yield* FileSystem.FileSystem;
                const parsedConfigs = new Map<string, ParsedCommandLine>();
                const parsedConfig = (file: string) => parsedConfigs.getOrInsertComputed(file, (at) => api.parseConfigFile(at));
                const following = (at: string) => (existsSync(at) ? (parsedConfig(at).projectReferences ?? []).map((reference) => (extname(reference.path) === '.json' ? reference.path : join(reference.path, TSCONFIG))) : []);
                const owners = new Map([...roots].map((root) => [root, root] as const));
                const reads = Record.fromIterableWith(configs, (config) => [
                    config,
                    Result.try({
                        try: () => {
                            const file = resolve(workspaceRoot, config);
                            const { fileNames } = parsedConfig(file);
                            const local = walk([file], (at) => following(at).filter((held) => findProjectForPath(relativize(held), owners) === posix.dirname(config)), new Set());
                            const references = [...local].flatMap((at) => (at === file && Array.isReadonlyArrayEmpty(fileNames) ? [] : following(at)));
                            return { config, local, external: walk(references, following, local).difference(local) };
                        },
                        catch: (cause) => new Cause.UnknownError(cause, `${config} does not parse as a tsconfig`),
                    }),
                ]);
                const present = yield* Effect.filter(Array.dedupe(Array.getSuccesses(Record.values(reads)).flatMap(({ local, external }) => [...local, ...external])), (at) => fs.exists(at), { concurrency: 'unbounded' });
                const snapshot = yield* Effect.acquireDisposable(Effect.try({ try: () => api.createSnapshot({ openProjects: present }), catch: unopened }));
                const opened = new Map(
                    yield* Effect.try({
                        try: () =>
                            present.flatMap((file) =>
                                Array.fromNullishOr(snapshot.getConfiguredProject(file)).map(
                                    ({ parsedCommandLine, program }) =>
                                        [
                                            file,
                                            {
                                                file,
                                                parsedCommandLine,
                                                chain: program.getConfigFileNames(),
                                                loaded: program.getSourceFileNames(),
                                                buildInfo: Array.fromNullishOr(api.getTsBuildInfoEmitOutputFilePath({ ...parsedCommandLine.options, build: Array.isReadonlyArrayNonEmpty(parsedCommandLine.projectReferences ?? []) })),
                                            },
                                        ] as const,
                                ),
                            ),
                        catch: unopened,
                    }),
                );
                const listed = Array.dedupe([...opened.values()].flatMap<string>(({ parsedCommandLine, chain, loaded }) => [...chain, ...parsedCommandLine.fileNames, ...loaded]))
                    .map(relativize)
                    .filter(paths.isWorkspacePath);
                const tracked = new Set((yield* glob(listed)).flat());
                const members = (held: ReadonlySet<string>) => [...held].flatMap((at) => Array.fromNullishOr(opened.get(at)));
                return Record.map(
                    reads,
                    Result.map((reached) => {
                        const home = resolve(workspaceRoot, posix.dirname(reached.config));
                        const local = members(reached.local);
                        const external = members(reached.external);
                        const holding = local.filter(({ parsedCommandLine }) => parsedCommandLine.fileNames.length > 0);
                        const own = local.filter(({ file }) => file === resolve(workspaceRoot, reached.config));
                        const checked = own.filter(({ parsedCommandLine: { fileNames, projectReferences = [] } }) => fileNames.length > 0 || holding.length + projectReferences.length === 0);
                        const declared = new Set<string>(external.flatMap(({ parsedCommandLine }) => parsedCommandLine.fileNames).filter((at) => !/\.(?:d\.[cm]?ts|json)$/u.test(at)));
                        const raws = local.map(({ file, parsedCommandLine: { raw } }) => ({ from: relativize(dirname(file)), ...Schema.decodeUnknownOption(TsconfigJson)(raw).pipe(Option.getOrElse(() => TsconfigJson.make({}))) }));
                        const placed = holding.map(({ file, loaded, buildInfo, parsedCommandLine: { options } }) => {
                            const offset = options.outDir === undefined || options.rootDir === undefined ? '.' : relative(options.rootDir, dirname(file));
                            const emitBase = join(options.outDir ?? dirname(file), paths.isContained(offset) ? offset : '.');
                            const scripts = options.emitDeclarationOnly === true ? [] : [join(emitBase, `**/*.{js,cjs,mjs,jsx}${options.sourceMap === true ? '{,.map}' : ''}`), ...(loaded.some((at) => extname(at) === '.json') ? [join(emitBase, '**/*.json')] : [])];
                            const declarations = options.declaration === true || options.composite === true ? [join(options.declarationDir ?? emitBase, `**/*.{d.ts,d.cts,d.mts}${options.declarationMap === true ? '{,.map}' : ''}`)] : [];
                            const emitted = options.noEmit === true ? [] : [...scripts, ...declarations].map(relativize);
                            const informed = buildInfo.map(relativize);
                            return { emitted, informed, cleared: Array.isReadonlyArrayEmpty(emitted) || [emitBase, options.declarationDir ?? emitBase].some((at) => paths.isContained(relative(at, dirname(file)))) ? [] : [...emitted, ...informed] };
                        });
                        const read = new Set([...[...local, ...external].flatMap(({ chain }) => chain), ...holding.flatMap<string>(({ parsedCommandLine, loaded }) => [...parsedCommandLine.fileNames, ...loaded.filter((at) => !declared.has(at))])].map(relativize));
                        const sources = listed.filter((at) => read.has(at));
                        const ignored = sources.filter((at) => !tracked.has(at));
                        return {
                            included: [
                                ...[...own.map(Struct.get('file')), ...reached.local.union(reached.external).difference(opened)].map(relativize),
                                ...raws
                                    .flatMap(({ from, files, include = files === undefined ? ['**/*'] : [] }) => include.map((pattern) => posix.join(from, pattern)))
                                    .map((at) => (/[.*?]/u.test(posix.basename(at)) ? at : posix.join(at, '**/*')))
                                    .map((at) => (posix.extname(at) === '' ? `${at}.{ts,tsx,mts,cts,js,jsx,mjs,cjs,json}` : at)),
                            ],
                            commands: (checked.length > 0 ? checked : holding).map(({ file, parsedCommandLine: { projectReferences = [] } }): Array.NonEmptyReadonlyArray<string> => {
                                const named = normalizePath(relative(home, file));
                                const built = projectReferences.length > 0;
                                return ['tsc', ...(built ? ['--build'] : []), ...(named === TSCONFIG ? [] : [...(built ? [] : ['-p']), named])];
                            }),
                            outputs: Array.dedupe(placed.flatMap(Struct.get('emitted'))),
                            informed: Array.dedupe(placed.flatMap(Struct.get('informed'))),
                            cleared: Array.dedupe(placed.flatMap(Struct.get('cleared'))),
                            sources: Array.dedupe([posix.join(posix.dirname(reached.config), MANIFEST), ...sources]),
                            ignored,
                            installed: [
                                ...raws
                                    .flatMap((tsconfig) => Array.ensure(tsconfig.extends ?? []))
                                    .filter((spec) => !isRelativePath(spec) && !isAbsolute(spec))
                                    .flatMap((spec) => Array.fromNullishOr(paths.findManifest(spec, join(workspaceRoot, reached.config)))),
                                ...ignored.map((at) => join(workspaceRoot, at)),
                            ],
                        };
                    }),
                );
            }, Effect.scoped),
        });
        const oxlintManifest = Option.filter(Option.fromUndefinedOr(paths.findManifest('oxlint', base)), () => Array.isReadonlyArrayNonEmpty(missedTsconfigs) || rootMissed);
        const members = [...tsRoots].filter((root) => root !== '.');
        const [discovered, scanned] = yield* Effect.all(
            [
                Effect.when(
                    Option.fromUndefinedOr(context.options.oxlintConfig).pipe(
                        Option.match({
                            onNone: () => glob([OXLINT_GLOB]),
                            onSome: (config) => Effect.sync(() => [[config].filter((at) => existsSync(join(workspaceRoot, at)))]),
                        }),
                    ),
                    Effect.succeed(Option.isSome(oxlintManifest)),
                ),
                Effect.when(
                    glob(
                        [SCRIPTS],
                        members.map((root) => posix.join(escapeGlob(root), '**')),
                    ),
                    Effect.succeed(Option.isSome(oxlintManifest) && rootMissed),
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const unowned = Option.getOrElse(scanned, Array.empty).flat();
        const heads = Option.getOrElse(discovered, Array.empty).flat();
        const oxlintConfigs = yield* Stream.paginate(
            { pending: heads.map((config): { readonly owner: string; readonly config: string; readonly inline?: unknown } => ({ owner: config, config })), seen: HashSet.fromIterable(heads.map((config) => [config, config])) },
            Effect.fnUntraced(function* ({ pending, seen }) {
                const level = yield* Effect.forEach(
                    pending,
                    Effect.fnUntraced(function* ({ owner, config, inline }) {
                        const at = join(workspaceRoot, config);
                        const unparsed = (cause: unknown) => new Cause.UnknownError(cause, `${config} does not parse as an oxlint configuration`);
                        const opened = /\.jsonc?$/u.test(config)
                            ? Effect.try({ try: (): unknown => readJsonFile(at), catch: unparsed })
                            : Effect.map(Effect.tryPromise({ try: (): Promise<{ readonly default: unknown }> => import(new URL(`?cache=${hashFile(at)}`, pathToFileURL(at)).href), catch: unparsed }), Struct.get('default'));
                        const { extends: bases = [], jsPlugins, overrides = [], options } = yield* Schema.decodeUnknownEffect(Oxlintrc)(inline === undefined ? yield* opened : inline);
                        const folder = posix.dirname(config);
                        const [local, named] = Array.partition(
                            [jsPlugins, ...overrides.map(Struct.get('jsPlugins'))].flatMap((plugins) => plugins ?? []),
                            (jsPlugin) => {
                                const specifier = Predicate.isString(jsPlugin) ? jsPlugin : jsPlugin.specifier;
                                const name = specifier
                                    .split('/')
                                    .slice(0, specifier.startsWith('@') ? 2 : 1)
                                    .join('/');
                                return isRelativePath(specifier) ? Result.succeed(posix.join(folder, specifier)) : Result.fail(npa(name).name ?? name);
                            },
                        );
                        return {
                            owner,
                            files: inline === undefined ? [config, ...local] : local,
                            named,
                            denyWarnings: options?.denyWarnings,
                            maxWarnings: options?.maxWarnings,
                            bases: bases.toReversed().map((extended) => (Predicate.isString(extended) ? { owner, config: posix.join(folder, extended) } : { owner, config, inline: extended })),
                        };
                    }),
                );
                const next = Array.dedupe(level.flatMap(Struct.get('bases'))).filter(({ owner, config, inline }) => inline !== undefined || !HashSet.has(seen, [owner, config]));
                return [
                    level,
                    Option.liftPredicate(
                        {
                            pending: next,
                            seen: HashSet.union(seen, HashSet.fromIterable(next.map(({ owner, config }) => [owner, config]))),
                        },
                        () => next.length > 0,
                    ),
                ] as const;
            }),
        ).pipe(Stream.runCollect);
        const governing = Record.collect(Array.groupBy(oxlintConfigs, Struct.get('owner')), (config, chain) => ({
            config,
            files: Array.dedupe(chain.flatMap(Struct.get('files'))),
            named: Array.dedupe(chain.flatMap(Struct.get('named'))),
            denyWarnings: chain.find((entry) => entry.denyWarnings !== undefined)?.denyWarnings ?? false,
            maxWarnings: chain.find((entry) => entry.maxWarnings !== undefined)?.maxWarnings,
        }));
        const catalogInputs = (getCatalogManager(workspaceRoot)?.getCatalogDefinitionFilePaths() ?? []).map((file) => (file === MANIFEST ? { json: posix.join('{workspaceRoot}', file), fields: ['catalog', 'catalogs', 'workspaces'] } : posix.join('{workspaceRoot}', file)));
        const namedInputs = context.nxJsonConfiguration.namedInputs ?? {};
        const upstreamManifest = 'manifest' in namedInputs ? '^manifest' : `^{projectRoot}/${MANIFEST}`;
        const compilerDeps = [context.options.compiler, ...context.options.patches];
        const manifestRoots = new Set(manifestFiles.map(posix.dirname));
        const oxlint = Option.map(oxlintManifest, (manifest) => {
            const backends = ['tsrs', 'oxlint-tsgolint'].filter((name) => paths.findManifest(name, base) !== undefined);
            const help = { command: `${context.exec()} oxlint --help`, example: { args: ['--type-check'] } };
            return {
                installed: [manifest],
                forProject: (folder: string) =>
                    Option.map(
                        Option.liftPredicate(folder, (at) => at !== '.' || unowned.length > 0),
                        (root) => {
                            const above = paths.ancestors(posix.join(root, TSCONFIG));
                            const held = context.options.oxlintConfig === undefined ? governing.filter(({ config }) => above.includes(posix.dirname(config)) || paths.ancestors(config).includes(root)) : governing;
                            const closest =
                                context.options.oxlintConfig === undefined
                                    ? Array.match(
                                          held.filter(({ config }) => above.includes(posix.dirname(config))),
                                          {
                                              onEmpty: () => undefined,
                                              onNonEmpty: (candidates) =>
                                                  Array.max(
                                                      candidates,
                                                      Order.mapInput(Order.Number, ({ config }) => config.length),
                                                  ),
                                          },
                                      )
                                    : held[0];
                            const nestedProjectRoots = root === '.' ? [] : members.filter((at) => paths.ancestors(at).includes(root));
                            const configFiles = Array.dedupe(held.flatMap(Struct.get('files')));
                            return {
                                options: {
                                    ...(context.options.oxlintConfig !== undefined && { config: context.options.oxlintConfig }),
                                    ...(closest?.denyWarnings === true && { denyWarnings: true }),
                                    ...(closest?.maxWarnings !== undefined && { maxWarnings: closest.maxWarnings }),
                                    ...(nestedProjectRoots.length > 0 && { nestedProjectRoots }),
                                    ...(root === '.' && { lintFilePatterns: unowned }),
                                },
                                inputs: [...Array.cartesianWith(['{workspaceRoot}'], [...(root === '.' ? unowned : []), ...configFiles], posix.join), ...(root === '.' ? [] : [posix.join('{projectRoot}', SCRIPTS)]), { externalDependencies: Array.dedupe(['oxlint', ...backends, ...held.flatMap(Struct.get('named'))]) }],
                                configFiles,
                                installed: [manifest],
                                help,
                            };
                        },
                    ),
            };
        });
        const packInputs = ['default', upstreamManifest, ...('version' in namedInputs ? ['^version'] : []), ...catalogInputs, { dependentTasksOutputFiles: '**/*' }];
        const synced = paths.findManifest('@nx/js', base) === undefined ? {} : { syncGenerators: ['@nx/js:typescript-sync'] };
        return (file: string) => {
            const root = posix.dirname(file);
            return Match.value({ registered: roots.has(root), name: posix.basename(file), root, manifested: manifestRoots.has(root) }).pipe(
                Match.when({ registered: false }, () => Effect.succeed(context.unregistered(root, [escapeGlob(file)]))),
                Match.when(
                    { name: TSCONFIG },
                    Effect.fnUntraced(function* () {
                        const program = yield* Effect.fromNullishOr(programs[file]).pipe(Effect.flatMap(Effect.fromResult));
                        const active = program.commands.length > 0;
                        const emitting = program.outputs.length > 0;
                        const publint = root !== '.' && isPublishable(manifests.get(root)) ? paths.findManifest('publint', join(workspaceRoot, root, MANIFEST)) : undefined;
                        const linted = Option.filter(oxlint, () => root !== '.' && active).pipe(Option.flatMap((linter) => linter.forProject(root)));
                        const inputs = tscInputs(program, upstreamManifest);
                        const depends = typedDependsOn(context);
                        const targets = [
                            ...(emitting
                                ? [
                                      {
                                          verb: 'build',
                                          technology: 'typescript',
                                          target: {
                                              executor: executor('build'),
                                              options: { commands: program.commands, ...(program.cleared.length > 0 && { stale: program.cleared.map((at) => posix.relative(root, at)) }), cwd: root },
                                              dependsOn: depends,
                                              cache: true,
                                              inputs: dedupeInputs([...inputs, { externalDependencies: [...compilerDeps] }]),
                                              outputs: Array.dedupe([...program.outputs, ...program.informed]).map((at) => posix.join('{workspaceRoot}', at)),
                                              ...synced,
                                              metadata: {
                                                  description: `${Array.isReadonlyArrayEmpty(program.cleared) ? 'Emits' : 'Removes earlier outputs, then emits'} JavaScript and declarations, type-checking every program it builds`,
                                                  help: { command: `${context.exec()} tsc --help`, example: { args: ['--listEmittedFiles'] } },
                                              },
                                          } satisfies TargetConfiguration,
                                      },
                                  ]
                                : []),
                            ...(root !== '.' && active && (!emitting || Option.isSome(linted) || publint !== undefined)
                                ? [
                                      {
                                          verb: 'check',
                                          target: {
                                              executor: executor('check'),
                                              options: {
                                                  ...linted.pipe(
                                                      Option.map((data) => ({ oxlint: data.options })),
                                                      Option.getOrUndefined,
                                                  ),
                                                  ...(!emitting && { tsc: { commands: program.commands, cwd: root } }),
                                                  ...(publint !== undefined && { publint: true }),
                                              },
                                              dependsOn: [...depends, ...(publint === undefined ? [] : [`${targetName('build')}{,--*}`])],
                                              cache: true,
                                              inputs: dedupeInputs([...inputs, ...(emitting ? [] : [{ externalDependencies: [...compilerDeps] }]), ...Option.toArray(linted).flatMap(Struct.get('inputs')), ...(publint === undefined ? [] : [...packInputs, { externalDependencies: ['publint'] }])]),
                                              ...(!emitting && program.informed.length > 0 && { outputs: program.informed.map((at) => posix.join('{workspaceRoot}', at)) }),
                                              ...(!emitting && synced),
                                              metadata: {
                                                  technologies: ['typescript', ...linted.pipe(Option.as('oxlint'), Option.toArray), ...(publint === undefined ? [] : ['publint'])],
                                                  description: 'Checks TypeScript types, Oxlint rules, and publishable package tarballs',
                                                  help: Option.match(linted, { onNone: () => ({ command: `${context.exec()} tsc --help`, example: { args: ['--extendedDiagnostics'] } }), onSome: Struct.get('help') }),
                                              },
                                          } satisfies TargetConfiguration,
                                      },
                                  ]
                                : []),
                            ...linted.pipe(
                                Option.map((data) => ({
                                    verb: 'fix',
                                    technology: 'oxlint',
                                    target: {
                                        executor: '@nx/oxlint:lint',
                                        options: { fix: true, ...data.options },
                                        dependsOn: depends,
                                        inputs: dedupeInputs([...inputs, ...data.inputs]),
                                        metadata: { description: 'Applies oxlint fixes to files of the project folder', help: data.help },
                                    } satisfies TargetConfiguration,
                                })),
                                Option.toArray,
                            ),
                            ...(!active && publint !== undefined ? [{ verb: 'check', technology: 'publint', target: makePublintTarget(context, packInputs) }] : []),
                        ];
                        return {
                            ...(Array.isReadonlyArrayNonEmpty(targets) && { projects: { [root]: { ...(!manifestRoots.has(root) && { metadata: { technologies: ['typescript'] } }), targets } } }),
                            sources: Array.dedupe([
                                ...program.sources,
                                ...program.included,
                                posix.join(escapeGlob(root), `**/{${MANIFEST},${TSCONFIG},project.json}`),
                                ...Option.toArray(linted).flatMap(Struct.get('configFiles')),
                                ...(context.options.oxlintConfig === undefined && Option.isSome(linted) ? [OXLINT_GLOB] : []),
                            ]),
                            installed: Array.dedupe([...program.installed, ...Option.toArray(linted).flatMap(Struct.get('installed')), ...Array.fromNullishOr(publint)]),
                        };
                    }),
                ),
                Match.when({ name: 'project.json', manifested: true }, () => Effect.succeed({ sources: [escapeGlob(file)], listings: [escapeGlob(posix.join(root, MANIFEST))] })),
                Match.when({ name: 'project.json' }, () =>
                    readCloudflareTarget(file, context).pipe(
                        Effect.map(
                            Option.match({
                                onNone: () => ({ sources: [escapeGlob(file), escapeGlob(posix.join(root, CLOUDFLARE))] }),
                                onSome: (worker) => ({
                                    projects: { [root]: { metadata: { technologies: ['cloudflare'] }, targets: [{ verb: 'typegen', technology: 'cloudflare', target: worker.target }] } },
                                    sources: Array.dedupe([escapeGlob(file), ...worker.sources.map(escapeGlob)]),
                                    installed: worker.installed,
                                }),
                            }),
                        ),
                    ),
                ),
                Match.when(
                    { root: '.' },
                    Effect.fnUntraced(function* () {
                        const rootManifest = manifests.get('.') ?? readJsonFile<PackageManifest>(join(workspaceRoot, MANIFEST));
                        const jscpd = yield* Option.orElse(
                            Array.findFirst(JSCPD_FILES, (at) => existsSync(join(workspaceRoot, at))),
                            () => Option.as(Option.fromUndefinedOr(rootManifest.jscpd), MANIFEST),
                        ).pipe(
                            Option.map(
                                Effect.fnUntraced(function* (config: string) {
                                    const unparsed = (cause: unknown) => new Cause.UnknownError(cause, `${config} does not parse as a jscpd configuration`);
                                    const raw = config === MANIFEST ? rootManifest.jscpd : yield* Effect.try({ try: (): unknown => readJsonFile(join(workspaceRoot, config)), catch: unparsed });
                                    const { pattern, ignore = [] } = yield* Schema.decodeUnknownEffect(JscpdConfig)(raw).pipe(Effect.mapError(unparsed));
                                    return {
                                        file: config,
                                        installed: Array.fromNullishOr(paths.findManifest('jscpd', join(workspaceRoot, MANIFEST))),
                                        inputs: [posix.join('{workspaceRoot}', pattern ?? '**/*'), ...Array.cartesianWith(['!{workspaceRoot}'], ignore, posix.join), posix.join('{workspaceRoot}', config), { runtime: 'jscpd --version' }],
                                    };
                                }),
                            ),
                            Effect.transposeOption,
                        );
                        const knip = yield* Option.fromUndefinedOr(paths.findManifest('knip', join(workspaceRoot, MANIFEST))).pipe(
                            Option.map(
                                Effect.fnUntraced(function* (manifest: string) {
                                    const { Plugins } = yield* Effect.tryPromise({
                                        try: (): Promise<unknown> => import(new URL('dist/plugins.js', pathToFileURL(manifest)).href),
                                        catch: (cause) => new Cause.UnknownError(cause, `${manifest} holds no knip plugin map at dist/plugins.js`),
                                    }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(KnipPlugins)));
                                    return { installed: [manifest], inputs: Array.dedupe(Record.values(Plugins).flatMap(({ config, isRootOnly }) => Array.cartesianWith([isRootOnly ? '{workspaceRoot}' : '{workspaceRoot}/**'], Predicate.isFunction(config) ? [] : config, posix.join))) };
                                }),
                            ),
                            Effect.transposeOption,
                        );
                        const foreign = [...manifests.values()].flatMap(({ os = [], name }) => (name !== undefined && (os.includes(`!${platform}`) || (!os.includes(platform) && os.some((system) => !system.startsWith('!')))) ? [`!${name}`] : []));
                        const rootProgram = yield* Option.fromUndefinedOr(programs[TSCONFIG]).pipe(Option.map(Effect.fromResult), Effect.transposeOption);
                        const noEmit = Option.filter(rootProgram, ({ commands, outputs }) => commands.length > 0 && outputs.length === 0);
                        const rootOxlint = Option.flatMap(oxlint, (linter) => linter.forProject('.'));
                        const { lock, pending, prune } = {
                            pnpm: { lock: [['pnpm', 'dedupe']], pending: [], prune: ['pnpm', 'store', 'prune'] },
                            npm: {
                                lock: [
                                    ['npm', 'install'],
                                    ['npm', 'dedupe'],
                                ],
                                pending: [['npm', 'rebuild']],
                                prune: ['npm', 'cache', 'verify'],
                            },
                            yarn: {
                                lock: [
                                    ['yarn', 'install'],
                                    ['yarn', 'dedupe'],
                                ],
                                pending: [],
                                prune: ['yarn', 'cache', 'clean'],
                            },
                            bun: {
                                lock: [
                                    ['bun', 'install'],
                                    ['bun', 'dedupe'],
                                ],
                                pending: [['bun', 'install', '--force', '--frozen-lockfile']],
                                prune: ['bun', 'pm', 'cache', 'rm'],
                            },
                        }[manager];
                        const typed = Option.isSome(noEmit) || Option.isSome(rootOxlint);
                        const targets = [
                            ...(typed || Option.isSome(knip)
                                ? [
                                      {
                                          verb: 'check',
                                          tool: 'typescript',
                                          target: {
                                              executor: executor('check'),
                                              options: {
                                                  ...rootOxlint.pipe(
                                                      Option.map((data) => ({ oxlint: data.options })),
                                                      Option.getOrUndefined,
                                                  ),
                                                  ...noEmit.pipe(
                                                      Option.map(({ commands }) => ({ tsc: { commands, cwd: '.' } })),
                                                      Option.getOrUndefined,
                                                  ),
                                                  ...knip.pipe(Option.as({ knip: { ...(context.options.knipConfig !== undefined && { config: context.options.knipConfig }), ...(foreign.length > 0 && { workspaces: foreign }) } }), Option.getOrUndefined),
                                              },
                                              dependsOn: [...(typed ? typedDependsOn(context) : []), ...knip.pipe(Option.as({ projects: ['*', ...foreign], target: 'codegen{,--*}' }), Option.toArray)],
                                              cache: true,
                                              inputs: dedupeInputs([
                                                  ...Option.toArray(rootOxlint).flatMap(Struct.get('inputs')),
                                                  ...Option.toArray(noEmit).flatMap((program) => [...tscInputs(program, upstreamManifest), { externalDependencies: [...compilerDeps] }]),
                                                  ...Option.toArray(knip).flatMap((found) => [
                                                      posix.join('{workspaceRoot}', '**/*.{js,mjs,cjs,jsx,ts,tsx,mts,cts,json,jsonc,json5}'),
                                                      ...found.inputs,
                                                      ...Array.fromNullishOr(context.options.knipConfig).map((config) => posix.join('{workspaceRoot}', config)),
                                                      posix.join('{workspaceRoot}', getLockFileName(manager)),
                                                      { externalDependencies: ['knip'] },
                                                  ]),
                                              ]),
                                              ...noEmit.pipe(
                                                  Option.filter(({ informed }) => informed.length > 0),
                                                  Option.map(({ informed }) => ({ outputs: informed.map((at) => posix.join('{workspaceRoot}', at)) })),
                                                  Option.getOrUndefined,
                                              ),
                                              ...(Option.isSome(noEmit) && synced),
                                              metadata: {
                                                  technologies: ['typescript', ...rootOxlint.pipe(Option.as('oxlint'), Option.toArray), ...knip.pipe(Option.as('knip'), Option.toArray)],
                                                  description: 'Checks root TypeScript programs, unowned Oxlint files, and workspace knip analysis',
                                                  help: { command: `${context.exec()} knip --help`, example: { args: ['--production'] } },
                                              },
                                          } satisfies TargetConfiguration,
                                      },
                                  ]
                                : []),
                            ...jscpd.pipe(
                                Option.map((found) => ({
                                    verb: 'check',
                                    tool: 'jscpd',
                                    technology: 'jscpd',
                                    target: {
                                        command: 'jscpd .',
                                        cache: true,
                                        inputs: found.inputs,
                                        metadata: {
                                            description: `Reports code duplicated across files ${found.file} selects`,
                                            help: { command: 'jscpd --help', example: { args: ['--changed'] } },
                                        },
                                    } satisfies TargetConfiguration,
                                })),
                                Option.toArray,
                            ),
                            ...rootOxlint.pipe(
                                Option.map((data) => ({
                                    verb: 'fix',
                                    merge: true,
                                    technology: 'oxlint',
                                    target: {
                                        executor: nxExecutor('run'),
                                        options: {
                                            commands: [[...context.exec().split(/\s+/u).filter(String.isNonEmpty), 'oxlint', ...Array.fromNullishOr(context.options.oxlintConfig).flatMap((config) => ['-c', config]), '--fix', ...unowned]],
                                            cwd: '.',
                                        },
                                        dependsOn: typedDependsOn(context),
                                        inputs: dedupeInputs(data.inputs),
                                        metadata: { description: 'Applies oxlint fixes to files outside every other TypeScript project', help: data.help },
                                    } satisfies TargetConfiguration,
                                })),
                                Option.toArray,
                            ),
                            {
                                verb: 'upgrade',
                                tool: manager,
                                technology: manager,
                                target: {
                                    executor: executor('upgrade'),
                                    options: { supported: context.options.supported, lock, unscripted: Array.fromNullishOr(getPackageManagerCommand(manager).ignoreScriptsFlag ?? (manager === 'yarn' ? '--mode=skip-build' : undefined)), pending },
                                    metadata: { description: `Upgrades exact dependency pins and updates the ${manager} lockfile`, help: { command: `${context.exec()} nx run --help`, example: { options: { dryRun: true } } } },
                                } satisfies TargetConfiguration,
                            },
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
                                            help: { command: `${prune.join(' ')} --help`, example: { args: [] } },
                                        },
                                    },
                                },
                            },
                            sources: Array.dedupe([
                                MANIFEST,
                                TSCONFIG,
                                ...JSCPD_FILES,
                                `*/**/${MANIFEST}`,
                                ...Array.fromNullishOr(context.options.knipConfig),
                                ...Option.toArray(rootProgram).flatMap((program) => [...program.sources, ...program.included]),
                                ...Option.toArray(rootOxlint).flatMap(Struct.get('configFiles')),
                                ...(context.options.oxlintConfig === undefined ? oxlint.pipe(Option.as(OXLINT_GLOB), Option.toArray) : [context.options.oxlintConfig]),
                                ...(Option.isSome(oxlint) ? [`**/${TSCONFIG}`, SCRIPTS, ...[...tsRoots].filter((at) => at !== '.').map((at) => `!${posix.join(escapeGlob(at), '**')}`)] : []),
                            ]),
                            installed: Array.dedupe([...Option.toArray(jscpd).flatMap(Struct.get('installed')), ...Option.toArray(knip).flatMap(Struct.get('installed')), ...Option.toArray(rootProgram).flatMap(Struct.get('installed')), ...Option.toArray(oxlint).flatMap(Struct.get('installed'))]),
                        };
                    }),
                ),
                Match.orElse(
                    Effect.fnUntraced(function* () {
                        const manifest = manifests.get(root) ?? readJsonFile<PackageManifest>(join(workspaceRoot, file));
                        const publishable = isPublishable(manifest);
                        const platforms = (manifest.os ?? []).filter((system) => !system.startsWith('!'));
                        const hasTs = tsRoots.has(root);
                        const publint = publishable && !hasTs ? paths.findManifest('publint', join(workspaceRoot, file)) : undefined;
                        const worker = yield* readCloudflareTarget(file, context);
                        const targets = [
                            ...(publishable
                                ? [
                                      {
                                          verb: 'pack',
                                          release: true,
                                          technology: 'npm',
                                          target: {
                                              executor: executor('pack'),
                                              options: { ...(context.options.outputPath !== undefined && { outputPath: context.options.outputPath }) },
                                              dependsOn: ['codegen{,--*}', `${targetName('build')}{,--*}`],
                                              cache: true,
                                              inputs: packInputs,
                                              outputs: [posix.join('{workspaceRoot}', escapeGlob(context.options.outputPath === undefined ? root : resolveOutput(context.options.outputPath, root)), '*.tgz')],
                                              metadata: { description: 'Packs the package tarball', help: { command: `${manager} pack --help`, example: { args: ['--json'] } } },
                                          } satisfies TargetConfiguration,
                                      },
                                  ]
                                : []),
                            ...(publint === undefined ? [] : [{ verb: 'check', technology: 'publint', target: makePublintTarget(context, packInputs) }]),
                            ...worker.pipe(
                                Option.map(({ target }) => ({ verb: 'typegen', technology: 'cloudflare', target })),
                                Option.toArray,
                            ),
                        ];
                        const technologies = [...(hasTs ? ['typescript'] : []), ...(publishable ? ['npm'] : []), ...worker.pipe(Option.as('cloudflare'), Option.toArray)];
                        return {
                            projects: {
                                [root]: {
                                    ...(publishable && { release: {} }),
                                    ...((technologies.length > 0 || platforms.length > 0) && {
                                        metadata: {
                                            ...(technologies.length > 0 && { technologies }),
                                            ...(platforms.length > 0 && { platforms }),
                                        },
                                    }),
                                    ...(targets.length > 0 && { targets }),
                                },
                            },
                            sources: Array.dedupe([escapeGlob(file), escapeGlob(posix.join(root, TSCONFIG)), escapeGlob(posix.join(root, CLOUDFLARE)), ...Option.toArray(worker).flatMap(Struct.get('sources')).map(escapeGlob)]),
                            installed: Array.dedupe([...Option.toArray(worker).flatMap(Struct.get('installed')), ...Array.fromNullishOr(publint)]),
                        };
                    }),
                ),
            );
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
