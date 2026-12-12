import { existsSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import type { loadConfig } from '@cloudflare/config';
import { escapeGlob, normalizePath, readJsonFile, type TargetConfiguration, type TargetDependencyConfig } from '@nx/devkit';
import { hashFile, isRelativePath, type PackageJson } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { paths } from '@rasm/nx/workspace/paths';
import type { API, ParsedCommandLine } from '@typescript/native/async';
import { Array, Cause, Effect, FileSystem, Function, Match, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type PackageManifest = Partial<PackageJson> & {
    readonly os?: readonly string[];
    readonly jscpd?: unknown;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'package.json';
const TSCONFIG = 'tsconfig.json';
const CLOUDFLARE = 'cloudflare.config.ts';
const VITE_CONFIG_FILES = ['vite.config.ts', 'vite.config.mts', 'vite.config.cts', 'vite.config.js', 'vite.config.mjs', 'vite.config.cjs'] as const;
const VITE_CONFIG_GLOB = 'vite.config.{js,mjs,ts,cjs,mts,cts}';
const SCRIPTS = '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}';
const WORKSPACE_SOURCES = '**/*.{ts,mts,cts,js,mjs,cjs,json}';
const STYLESHEETS = '**/*.css';
const THEME_CONFIG = 'theme.config.ts';
const OXLINT_GLOB = '**/{.oxlintrc.json,.oxlintrc.jsonc,oxlint.config.ts,oxlint.config.mts}';
const JSCPD_FILES = ['.jscpd.json', '.config/jscpd.json', '.config/.jscpd.json'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.NonEmptyString),
        compiler: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('typescript'))),
        patches: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
        oxlintConfig: Schema.optionalKey(Schema.NonEmptyString),
        stylelintConfig: Schema.optionalKey(Schema.NonEmptyString),
        knipConfig: Schema.optionalKey(Schema.NonEmptyString),
        supported: Schema.Record(Schema.String, Schema.Struct({ package: Schema.String, file: Schema.String, path: Schema.Array(Schema.String) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
) {}

const PackageExports = Schema.Struct({ exports: Schema.Struct({ '.': Schema.Struct({ import: Schema.String }) }) });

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

const StylelintConfig = Schema.Struct({
    extends: Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.Unknown), Schema.Array(Schema.Unknown)]).pipe(Schema.optionalKey),
    plugins: Schema.Array(Schema.Unknown).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPublishable = (manifest: PackageManifest): boolean => manifest.version !== undefined && manifest.private !== true;

const isForeign = ({ os = [] }: PackageManifest): boolean => os.includes(`!${platform}`) || (!os.includes(platform) && os.some((system) => !system.startsWith('!')));

const walkEffect = <E, R>(pending: readonly string[], next: (at: string) => Effect.Effect<readonly string[], E, R>, seen: ReadonlySet<string>): Effect.Effect<ReadonlySet<string>, E, R> =>
    Array.match(Array.dedupe(pending.filter((at) => !seen.has(at))), {
        onEmpty: () => Effect.succeed(seen),
        onNonEmpty: (fresh) => Effect.forEach(fresh, next, { concurrency: 'unbounded' }).pipe(Effect.flatMap((nexts) => walkEffect(nexts.flat(), next, new Set([...seen, ...fresh])))),
    });

const readCloudflareTarget = (file: string, { workspaceRoot, exec, relativize, readJson }: Plugin<Options>) => {
    const cfFile = posix.join(posix.dirname(file), CLOUDFLARE);
    const at = join(workspaceRoot, cfFile);
    const unresolved = (cause: unknown) => new Cause.UnknownError(cause, `${cfFile} resolves no @cloudflare/config through cf`);
    return existsSync(at) && paths.findManifest('cf', join(workspaceRoot, file)) !== undefined
        ? Effect.asSome(
              Effect.gen(function* () {
                  const manifest = yield* Effect.try({ try: () => findPackageJSON('@cloudflare/config', createRequire(at).resolve('cf/package.json')), catch: unresolved }).pipe(Effect.flatMap(Effect.fromNullishOr));
                  const { exports } = yield* Effect.fromOption(readJson(manifest, PackageExports), () => unresolved(manifest));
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
                          inputs: [...sources.map((source) => paths.fileset(source)), { externalDependencies: ['cf'] }],
                          outputs: ['{projectRoot}/.cloudflare/types'],
                          metadata: {
                              description: typed ? 'Generates Worker binding types, runtime types coming from @cloudflare/workers-types' : 'Generates Worker binding and runtime types',
                              help: { command: `${exec()} cf workers types --help`, example: { args: ['--mode', 'production'] } },
                          },
                      } satisfies TargetConfiguration,
                  };
              }),
          )
        : Effect.succeedNone;
};

const makePublintTarget = ({ executor, targetGlob, exec, joinInputs }: Plugin<Options>, packInputs: NonNullable<TargetConfiguration['inputs']>, split: boolean) => ({
    verb: 'check',
    ...(split && { tool: 'publint' }),
    technology: 'publint',
    target: {
        executor: executor('check'),
        options: { publint: true },
        dependsOn: [targetGlob('codegen'), targetGlob('build')],
        cache: true,
        inputs: joinInputs([...packInputs, { externalDependencies: ['publint'] }]),
        metadata: {
            description: 'Lints the tarball npm publish packs against its package.json, failing on a warning',
            help: { command: `${exec()} publint run --help`, example: { args: ['--level', 'warning'] } },
        },
    } satisfies TargetConfiguration,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/{${TSCONFIG},${MANIFEST},project.json}`,
    versionActions: '@nx/js/src/release/version-actions',
    options: Options,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, isProject, relativize, glob, executor, nxExecutor, targetName, targetGlob, readProjectName, readDeclaredTargets, resolveOutput, joinInputs } = context;
        const [{ detectPackageManager }, { findProjectForPath, getCatalogManager, getLockFileName }, { Dependencies }, { Inputs }, { readTsconfigEmit }] = yield* Effect.all(
            [Effect.promise(() => import('@nx/devkit')), Effect.promise(() => import('@nx/devkit/internal')), Effect.promise(() => import('@rasm/nx/workspace/dependencies')), Effect.promise(() => import('@rasm/nx/workspace/inputs')), Effect.promise(() => import('@rasm/nx/workspace/tsconfig'))],
            { concurrency: 'unbounded' },
        );
        const manager = detectPackageManager(workspaceRoot);
        const base = join(workspaceRoot, MANIFEST);
        const roots = new Set([...new Set(context.configFiles.map(posix.dirname))].filter((root) => (root === '.' ? context.configFiles.includes(MANIFEST) : isProject(root))));
        const owners = new Map([...roots].map((root) => [root, root] as const));
        const tsRoots = new Set(context.configFiles.filter((file) => posix.basename(file) === TSCONFIG && roots.has(posix.dirname(file))).map(posix.dirname));
        const manifestFiles = context.configFiles.filter((file) => posix.basename(file) === MANIFEST && roots.has(posix.dirname(file)));
        const rootMissed = missed.includes(MANIFEST);
        const rootTsconfig = ['tsconfig.base.json', 'tsconfig.json'].find((at) => existsSync(join(workspaceRoot, at)));
        const viteConfigCache = new Map<string, boolean>();
        const hasViteConfig = (root: string): boolean => viteConfigCache.getOrInsertComputed(root, (at) => VITE_CONFIG_FILES.some((name) => existsSync(join(workspaceRoot, at, name))));
        const manifests = new Map<string, PackageManifest>();
        const manifestOf = (root: string): PackageManifest => manifests.getOrInsertComputed(root, (at) => readJsonFile(join(workspaceRoot, at, MANIFEST)));
        const missedTsconfigs = Array.dedupe([...missed.filter((file) => posix.basename(file) === TSCONFIG && roots.has(posix.dirname(file))), ...(rootMissed && tsRoots.has('.') ? [TSCONFIG] : [])]);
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
                    .filter(paths.isWorkspacePath);
                const tracked = new Set((yield* glob(['**/*'])).flat());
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
                        const ignored = sources.filter((at) => !tracked.has(at) && (findProjectForPath(at, owners) ?? owner) === owner);
                        const owned = Array.dedupe([posix.join(owner, MANIFEST), ...sources]);
                        const externalRoots = Array.dedupe(
                            Array.filterMap(external, (entry) => {
                                const depRoot = findProjectForPath(relativize(entry.file), owners);
                                return depRoot !== undefined && depRoot !== owner && entry.parsedCommandLine.options.noEmit !== true && entry.parsedCommandLine.fileNames.length > 0 ? Result.succeed(depRoot) : Result.failVoid;
                            }),
                        );
                        const specifiers = raws.flatMap((tsconfig) => Array.ensure(tsconfig.extends ?? [])).filter((spec) => !isRelativePath(spec) && !isAbsolute(spec));
                        return {
                            externalRoots,
                            sources: [
                                ...owned,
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
                            inputs: [...Array.difference(owned, Array.fromNullishOr(rootTsconfig)).map((at) => (ignored.includes(at) ? { fileset: paths.fileset(at), includeIgnored: true } : paths.fileset(at))), upstreamManifest, { dependentTasksOutputFiles: '**/*.{d.ts,d.cts,d.mts}', transitive: true }],
                            installed: [...(specifiers.length > 0 ? Inputs.packages({ workspaceRoot, file: reached.config, specifiers, loaded: [] }).installed : []), ...ignored.map((at) => join(workspaceRoot, at))],
                        };
                    }),
                );
            }, Effect.scoped),
        });
        const oxlintManifest = Option.filter(Option.fromUndefinedOr(paths.findManifest('oxlint', base)), () => Array.isReadonlyArrayNonEmpty(missedTsconfigs) || rootMissed);
        const stylelintConfig = Option.filter(Option.fromUndefinedOr(context.options.stylelintConfig), (config) => existsSync(join(workspaceRoot, config)));
        const stylelintManifest = Option.all({ manifest: Option.fromUndefinedOr(paths.findManifest('stylelint', base)), config: stylelintConfig });
        const members = [...tsRoots].filter((root) => root !== '.');
        const [discovered, scanned, cssDiscovered] = yield* Effect.all(
            [
                Option.isSome(oxlintManifest) ? Effect.asSome(UndefinedOr.match(context.options.oxlintConfig, { onUndefined: () => glob([OXLINT_GLOB]), onDefined: (config) => Effect.sync(() => [[config].filter((at) => existsSync(join(workspaceRoot, at)))]) })) : Effect.succeedNone,
                Option.isSome(oxlintManifest) && rootMissed
                    ? Effect.asSome(
                          glob(
                              [SCRIPTS],
                              members.map((root) => posix.join(escapeGlob(root), '**')),
                          ),
                      )
                    : Effect.succeedNone,
                Option.isSome(stylelintManifest) ? Effect.asSome(glob([STYLESHEETS])) : Effect.succeedNone,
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
                }).pipe(Effect.map(Struct.get('default')), Effect.flatMap(Schema.decodeUnknownEffect(StylelintConfig)));
                const configSpecifiers = [...Array.ensure(loadedConfig.extends ?? []), ...(loadedConfig.plugins ?? [])].filter(Predicate.isString);
                const graph = Inputs.imports({ workspaceRoot, file: config, specifiers: ['stylelint', ...configSpecifiers] });
                return {
                    config,
                    staticInputs: [paths.fileset(config), ...graph.static.workspace.map(({ root }) => paths.fileset(root, WORKSPACE_SOURCES))],
                    staticSources: [config, ...graph.static.workspace.map(({ root }) => posix.join(escapeGlob(root), WORKSPACE_SOURCES))],
                    staticExternal: Array.dedupe(['stylelint', ...graph.static.packages]),
                    dynamic: graph.dynamic,
                    installed: Array.dedupe([manifest, ...graph.static.installed, ...graph.dynamic.flatMap(Struct.get('installed'))]),
                    help: { command: `${context.exec()} stylelint --help`, example: { args: ['--fix'] } },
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
            readonly (Pick<ReturnType<typeof Inputs.imports>['static'], 'packages' | 'installed'> & { readonly files: readonly string[]; readonly workspace: readonly string[]; readonly denyWarnings?: boolean | undefined; readonly maxWarnings?: number | undefined })[],
            Cause.UnknownError | Schema.SchemaError
        > =>
            Effect.gen(function* () {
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
                        return isRelativePath(specifier) ? Result.succeed(posix.join(folder, specifier)) : Result.fail(specifier);
                    },
                );
                const { workspace, packages, installed } = Inputs.imports({ workspaceRoot, file: config, specifiers: named }).static;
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
        const catalogInputs = (getCatalogManager(workspaceRoot)?.getCatalogDefinitionFilePaths() ?? []).map((file) => (file === MANIFEST ? { json: paths.fileset(file), fields: ['catalog', 'catalogs', 'workspaces'] } : paths.fileset(file)));
        const compilerDeps = [context.options.compiler, ...context.options.patches];
        const manifestRoots = new Set(manifestFiles.map(posix.dirname));
        const projectAncestors = [...roots].filter((at) => at !== '.').map((at) => [at, new Set(paths.ancestors(at))] as const);
        const emptyStylelint = { targets: [], sources: Array.empty<string>(), installed: Array.empty<string>() };
        const stylelintTargets = (root: string) =>
            stylelintData.pipe(
                Option.filter(() => root !== '.' && cssRoots.has(root)),
                Option.match({
                    onNone: () => ({ ...emptyStylelint, sources: Option.isSome(stylelintData) && root !== '.' ? [posix.join(escapeGlob(root), STYLESHEETS)] : Array.empty<string>() }),
                    onSome: ({ config, staticInputs, staticSources, staticExternal, dynamic, installed, help }) => {
                        const nested = projectAncestors.filter(([, ancestors]) => ancestors.has(root)).map(([child]) => posix.relative(root, child));
                        const themeConfig = posix.join(root, THEME_CONFIG);
                        const hasThemeConfig = existsSync(join(workspaceRoot, themeConfig));
                        const manifest = manifestRoots.has(root) ? manifestOf(root) : undefined;
                        const declared = new Set([...Array.fromNullishOr(manifest?.name), ...(manifest === undefined ? [] : Schema.decodeOption(Dependencies)(manifest).pipe(Option.map(Dependencies.names), Option.getOrElse(Array.empty)))]);
                        const matched = dynamic.filter(({ name }) => declared.has(name));
                        const extra = hasThemeConfig ? Inputs.imports({ workspaceRoot, file: themeConfig }).static : { workspace: matched.flatMap(Struct.get('workspace')), packages: matched.flatMap(Struct.get('packages')), installed: matched.flatMap(Struct.get('installed')) };
                        const extraRoots = Array.dedupe(extra.workspace.map(Struct.get('root')));
                        const inputs = joinInputs([
                            posix.join('{projectRoot}', STYLESHEETS),
                            ...nested.map((child) => `!${posix.join('{projectRoot}', escapeGlob(child), '**')}`),
                            `^${posix.join('{projectRoot}', STYLESHEETS)}`,
                            ...(hasThemeConfig ? [posix.join('{projectRoot}', THEME_CONFIG)] : []),
                            ...staticInputs,
                            ...extraRoots.map((depRoot) => paths.fileset(depRoot, WORKSPACE_SOURCES)),
                            { externalDependencies: [...staticExternal, ...extra.packages] },
                        ]);
                        const baseArgs = ['stylelint', '--config', posix.relative(root, config), '--max-warnings', '0', ...nested.flatMap((child) => ['--ignore-pattern', `${child}/**`])];
                        const env = { NODE_OPTIONS: '--throw-deprecation' };
                        return {
                            targets: [
                                {
                                    verb: 'check',
                                    tool: 'stylelint',
                                    technology: 'stylelint',
                                    target: {
                                        executor: 'nx:run-commands',
                                        options: { command: [...baseArgs, STYLESHEETS], cwd: root, env },
                                        cache: true,
                                        inputs,
                                        metadata: { description: 'Lints project stylesheets with Stylelint, failing on any warning', help },
                                    } satisfies TargetConfiguration,
                                },
                                {
                                    verb: 'fix',
                                    tool: 'stylelint',
                                    technology: 'stylelint',
                                    target: {
                                        executor: 'nx:run-commands',
                                        options: { command: [...baseArgs, '--fix', STYLESHEETS], cwd: root, env },
                                        inputs,
                                        metadata: { description: 'Applies Stylelint fixes to project stylesheets', help },
                                    } satisfies TargetConfiguration,
                                },
                            ],
                            sources: [posix.join(escapeGlob(root), STYLESHEETS), escapeGlob(themeConfig), ...staticSources, ...extraRoots.map((depRoot) => posix.join(escapeGlob(depRoot), WORKSPACE_SOURCES))],
                            installed: Array.dedupe([...installed, ...extra.installed]),
                        };
                    },
                }),
            );
        const ancestorsByMember = members.map((at) => [at, new Set(paths.ancestors(at))] as const);
        const linter = Option.map(oxlintManifest, (manifest) => {
            const backends = ['tsrs', 'oxlint-tsgolint'].filter((name) => paths.findManifest(name, base) !== undefined);
            const help = { command: `${context.exec()} oxlint --help`, example: { args: ['--type-check'] } };
            return (folder: string) =>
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
                        const nestedProjectRoots = root === '.' ? [] : ancestorsByMember.filter(([, ancestors]) => ancestors.has(root)).map(([at]) => at);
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
                                ...[...(root === '.' ? unowned : []), ...configFiles].map((at) => paths.fileset(at)),
                                ...workspace.map((at) => paths.fileset(at, WORKSPACE_SOURCES)),
                                ...(root === '.' ? [] : [posix.join('{projectRoot}', SCRIPTS)]),
                                { externalDependencies: Array.dedupe(['oxlint', ...backends, ...held.flatMap(Struct.get('packages'))]) },
                            ],
                            sources: [...configFiles, ...workspace.map((at) => posix.join(escapeGlob(at), WORKSPACE_SOURCES))],
                            installed: [manifest, ...Array.dedupe(held.flatMap(Struct.get('installed')))],
                            help,
                        };
                    },
                );
        });
        const packInputs = ['default', upstreamManifest, ...('version' in namedInputs ? ['^version'] : []), ...catalogInputs, { dependentTasksOutputFiles: '**/*' }];
        const synced = paths.findManifest('@nx/js', base) === undefined ? {} : { syncGenerators: ['@nx/js:typescript-sync'] };
        const jsonCache: NonNullable<Parameters<typeof readTsconfigEmit>[2]> = new Map();
        const byPackageName = new Map(
            Array.filterMap(manifestFiles, (at) => {
                const root = posix.dirname(at);
                return Result.fromNullishOr(manifestOf(root).name, Function.constVoid).pipe(Result.map((name) => [name, root] as const));
            }),
        );
        const checkedDepCache = new Map<string, { readonly depRoot: string; readonly project: string; readonly ts: ReturnType<typeof readTsconfigEmit>; readonly vite: boolean }>();
        const dependencyEdges = (root: string, externalRoots: readonly string[], generated: string | TargetDependencyConfig = `^${targetGlob('codegen')}`) => {
            const declaredRoots = manifestRoots.has(root) ? Array.filterMap(Schema.decodeOption(Dependencies)(manifestOf(root)).pipe(Option.map(Dependencies.names), Option.getOrElse(Array.empty)), (pkg) => Result.fromNullishOr(byPackageName.get(pkg), Function.constVoid)) : [];
            const depRoots = Array.dedupe([...externalRoots, ...declaredRoots]).filter((depRoot) => depRoot !== root);
            const checkedDeps = depRoots.map((depRoot) =>
                checkedDepCache.getOrInsertComputed(depRoot, (at) => ({
                    depRoot: at,
                    project: readProjectName(at),
                    ts: UndefinedOr.match(programs[posix.join(at, TSCONFIG)], {
                        onUndefined: () => readTsconfigEmit(workspaceRoot, at, jsonCache),
                        onDefined: Result.match({
                            onFailure: () => readTsconfigEmit(workspaceRoot, at, jsonCache),
                            onSuccess: (program) => ({ emitting: program.outputs.length > 0, sources: program.sources, installed: program.installed }),
                        }),
                    }),
                    vite: hasViteConfig(at),
                })),
            );
            const hybridNames = Array.dedupe(checkedDeps.filter(({ depRoot, ts, vite }) => tsRoots.has(depRoot) && ts.emitting && vite).map(Struct.get('project')));
            const emittingNonHybridNames = Array.dedupe(
                checkedDeps.filter(({ depRoot, ts, vite }) => !(tsRoots.has(depRoot) && ts.emitting && vite) && (ts.emitting || vite || Record.keys(readDeclaredTargets(depRoot)).some((name) => name === targetName('build') || name.startsWith(`${targetName('build')}--`)))).map(Struct.get('project')),
            );
            const dependsOn: (string | TargetDependencyConfig)[] =
                hybridNames.length > 0
                    ? [targetGlob('codegen'), generated, targetGlob('typegen'), `^${targetGlob('typegen')}`, { projects: hybridNames, target: targetName('build', 'typescript') }, ...(emittingNonHybridNames.length > 0 ? [{ projects: emittingNonHybridNames, target: targetGlob('build') }] : [])]
                    : [targetGlob('codegen'), generated, targetGlob('typegen'), `^${targetGlob('typegen')}`, `^${targetGlob('build')}`];
            return {
                dependsOn,
                sources: checkedDeps.flatMap(({ depRoot, ts }) => [...ts.sources, posix.join(escapeGlob(depRoot), VITE_CONFIG_GLOB)]),
                installed: checkedDeps.flatMap(({ ts }) => ts.installed),
            };
        };
        return (file: string) => {
            const root = posix.dirname(file);
            return Match.value({ registered: roots.has(root), name: posix.basename(file), root, manifested: manifestRoots.has(root), foreign: manifestRoots.has(root) && isForeign(manifestOf(root)) }).pipe(
                Match.when({ registered: false }, () => Effect.succeed(context.unregistered(root, [escapeGlob(file)]))),
                Match.when({ name: TSCONFIG, foreign: true }, () => Effect.succeed({ sources: [escapeGlob(file), escapeGlob(posix.join(root, MANIFEST))] })),
                Match.when(
                    { name: TSCONFIG },
                    Effect.fnUntraced(function* () {
                        const program = yield* Effect.fromNullishOr(programs[file]).pipe(Effect.flatMap(Effect.fromResult));
                        const active = program.commands.length > 0;
                        const activeSub = root !== '.' && active;
                        const emitting = program.outputs.length > 0;
                        const hybrid = emitting && hasViteConfig(root);
                        const publint = root !== '.' && manifestRoots.has(root) && isPublishable(manifestOf(root)) ? paths.findManifest('publint', join(workspaceRoot, root, MANIFEST)) : undefined;
                        const linted = Option.filter(linter, () => activeSub).pipe(Option.flatMap((forProject) => forProject(root)));
                        const stylelint = stylelintTargets(root);
                        const hasStylelint = Array.isReadonlyArrayNonEmpty(stylelint.targets);
                        const dep = dependencyEdges(root, program.externalRoots);
                        const hasTsCheck = !emitting || Option.isSome(linted);
                        const splitCheck = hasStylelint || (publint !== undefined && hasTsCheck);
                        const includePublint = activeSub && !splitCheck && publint !== undefined;
                        const checkEnabled = activeSub && (hasTsCheck || includePublint);
                        const staticCheck = emitting
                            ? { options: {}, inputs: [], target: {} }
                            : {
                                  options: { tsc: { commands: program.commands, cwd: root } },
                                  inputs: [{ externalDependencies: [...compilerDeps] }],
                                  target: { ...(program.informed.length > 0 && { outputs: program.informed.map((at) => paths.fileset(at)) }), ...synced },
                              };
                        const combinedPublint = includePublint
                            ? {
                                  options: { publint: true },
                                  dependsOn: [targetGlob('build')],
                                  inputs: [...packInputs, { externalDependencies: ['publint'] }],
                                  technologies: ['publint'],
                                  description: 'Checks TypeScript types, Oxlint rules, and publishable package tarballs',
                              }
                            : {
                                  options: {},
                                  dependsOn: [],
                                  inputs: [],
                                  technologies: [],
                                  description: 'Checks TypeScript types and Oxlint rules',
                              };
                        const targets = [
                            ...(emitting
                                ? [
                                      {
                                          verb: 'build',
                                          ...(hybrid && { tool: 'typescript' }),
                                          technology: 'typescript',
                                          target: {
                                              executor: executor('build'),
                                              options: { commands: program.commands, ...(program.cleared.length > 0 && { stale: program.cleared.map((at) => posix.relative(root, at)) }), cwd: root },
                                              dependsOn: dep.dependsOn,
                                              cache: true,
                                              inputs: joinInputs([...program.inputs, { externalDependencies: [...compilerDeps] }]),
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
                            ...(checkEnabled
                                ? [
                                      {
                                          verb: 'check',
                                          ...(splitCheck && { tool: 'typescript' }),
                                          target: {
                                              executor: executor('check'),
                                              options: { ...Option.match(linted, { onNone: () => ({}), onSome: (data) => ({ oxlint: data.options }) }), ...staticCheck.options, ...combinedPublint.options },
                                              dependsOn: [...dep.dependsOn, ...combinedPublint.dependsOn],
                                              cache: true,
                                              inputs: joinInputs([...program.inputs, ...staticCheck.inputs, ...Option.toArray(linted).flatMap(Struct.get('inputs')), ...combinedPublint.inputs]),
                                              ...staticCheck.target,
                                              metadata: {
                                                  technologies: ['typescript', ...linted.pipe(Option.as('oxlint'), Option.toArray), ...combinedPublint.technologies],
                                                  description: combinedPublint.description,
                                                  help: Option.match(linted, { onNone: () => ({ command: `${context.exec()} tsc --help`, example: { args: ['--extendedDiagnostics'] } }), onSome: Struct.get('help') }),
                                              },
                                          } satisfies TargetConfiguration,
                                      },
                                  ]
                                : []),
                            ...(publint !== undefined && !includePublint ? [makePublintTarget(context, packInputs, checkEnabled || hasStylelint)] : []),
                            ...Option.toArray(linted).map((data) => ({
                                verb: 'fix',
                                ...(hasStylelint && { tool: 'oxlint' }),
                                technology: 'oxlint',
                                target: {
                                    executor: '@nx/oxlint:lint',
                                    options: { fix: true, ...data.options },
                                    dependsOn: dep.dependsOn,
                                    inputs: joinInputs([...program.inputs, ...data.inputs]),
                                    metadata: { description: 'Applies oxlint fixes to files of the project folder', help: data.help },
                                } satisfies TargetConfiguration,
                            })),
                            ...stylelint.targets,
                        ];
                        return {
                            ...(Array.isReadonlyArrayNonEmpty(targets) && { projects: { [root]: { ...(!manifestRoots.has(root) && { metadata: { technologies: ['typescript'] } }), targets } } }),
                            sources: Array.dedupe([
                                ...program.sources,
                                posix.join(escapeGlob(root), `**/{${MANIFEST},${TSCONFIG},project.json}`),
                                posix.join(escapeGlob(root), VITE_CONFIG_GLOB),
                                ...dep.sources,
                                ...Option.toArray(linted).flatMap(Struct.get('sources')),
                                ...(context.options.oxlintConfig === undefined && Option.isSome(linted) ? [OXLINT_GLOB] : []),
                                ...stylelint.sources,
                            ]),
                            installed: Array.dedupe([...program.installed, ...dep.installed, ...Option.toArray(linted).flatMap(Struct.get('installed')), ...stylelint.installed, ...Array.fromNullishOr(publint)]),
                        };
                    }),
                ),
                Match.when({ name: 'project.json', manifested: true }, () => Effect.succeed({ sources: [escapeGlob(file)], listings: [escapeGlob(posix.join(root, MANIFEST))] })),
                Match.when({ name: 'project.json' }, () =>
                    readCloudflareTarget(file, context).pipe(
                        Effect.map((worker) => {
                            const stylelint = tsRoots.has(root) ? emptyStylelint : stylelintTargets(root);
                            const targets = [...Option.toArray(worker).map(({ target }) => ({ verb: 'typegen', technology: 'cloudflare', target })), ...stylelint.targets];
                            return {
                                ...(Array.isReadonlyArrayNonEmpty(targets) && { projects: { [root]: { ...(Option.isSome(worker) && { metadata: { technologies: ['cloudflare'] } }), targets } } }),
                                sources: Array.dedupe([escapeGlob(file), escapeGlob(posix.join(root, CLOUDFLARE)), ...stylelint.sources, ...Option.toArray(worker).flatMap(Struct.get('sources')).map(escapeGlob)]),
                                installed: Array.dedupe([...stylelint.installed, ...Option.toArray(worker).flatMap(Struct.get('installed'))]),
                            };
                        }),
                    ),
                ),
                Match.when(
                    { root: '.' },
                    Effect.fnUntraced(function* () {
                        const rootManifest = manifestOf('.');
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
                                        inputs: [posix.join('{workspaceRoot}', pattern ?? '**/*'), ...Array.cartesianWith(['!{workspaceRoot}'], ignore, posix.join), paths.fileset(config), { runtime: 'jscpd --version' }],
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
                        const foreign = manifestFiles.map((at) => manifestOf(posix.dirname(at))).flatMap((manifest) => (manifest.name !== undefined && isForeign(manifest) ? [`!${manifest.name}`] : []));
                        const generated = { projects: ['*', ...foreign], target: targetGlob('codegen') };
                        const rootProgram = yield* Option.fromUndefinedOr(programs[TSCONFIG]).pipe(Option.map(Effect.fromResult), Effect.transposeOption);
                        const noEmit = Option.filter(rootProgram, ({ commands, outputs }) => commands.length > 0 && outputs.length === 0);
                        const rootOxlint = Option.flatMap(linter, (forProject) => forProject('.'));
                        const row = {
                            pnpm: { lock: [['dedupe']], pending: [], prune: ['store', 'prune'], unscripted: undefined },
                            npm: { lock: [['install'], ['dedupe']], pending: [['rebuild']], prune: ['cache', 'verify'], unscripted: undefined },
                            yarn: { lock: [['install'], ['dedupe']], pending: [], prune: ['cache', 'clean'], unscripted: '--mode=skip-build' },
                            bun: { lock: [['install'], ['dedupe']], pending: [['install', '--force', '--frozen-lockfile']], prune: ['pm', 'cache', 'rm'], unscripted: undefined },
                        }[manager];
                        const prune = [manager, ...row.prune];
                        const typed = Option.isSome(noEmit) || Option.isSome(rootOxlint);
                        const rootDeps = dependencyEdges('.', Option.match(rootProgram, { onNone: Array.empty, onSome: Struct.get('externalRoots') }), generated);
                        const targets = [
                            ...(typed || Option.isSome(knip)
                                ? [
                                      {
                                          verb: 'check',
                                          tool: 'typescript',
                                          target: {
                                              executor: executor('check'),
                                              options: {
                                                  ...Option.match(rootOxlint, { onNone: () => ({}), onSome: (data) => ({ oxlint: data.options }) }),
                                                  ...Option.match(noEmit, { onNone: () => ({}), onSome: ({ commands }) => ({ tsc: { commands, cwd: '.' } }) }),
                                                  ...Option.match(knip, { onNone: () => ({}), onSome: () => ({ knip: { ...(context.options.knipConfig !== undefined && { config: context.options.knipConfig }), ...(foreign.length > 0 && { workspaces: foreign }) } }) }),
                                              },
                                              dependsOn: typed ? rootDeps.dependsOn : [generated],
                                              cache: true,
                                              inputs: joinInputs([
                                                  ...Option.toArray(rootOxlint).flatMap(Struct.get('inputs')),
                                                  ...Option.toArray(noEmit).flatMap((program) => [...program.inputs, { externalDependencies: [...compilerDeps] }]),
                                                  ...Option.toArray(knip).flatMap((found) => [
                                                      posix.join('{workspaceRoot}', '**/*.{js,mjs,cjs,jsx,ts,tsx,mts,cts,json,jsonc,json5}'),
                                                      ...found.inputs,
                                                      ...Array.fromNullishOr(context.options.knipConfig).map((config) => paths.fileset(config)),
                                                      paths.fileset(getLockFileName(manager)),
                                                      { externalDependencies: ['knip'] },
                                                  ]),
                                              ]),
                                              ...Option.match(noEmit, { onNone: () => ({}), onSome: ({ informed }) => ({ ...(informed.length > 0 && { outputs: informed.map((at) => paths.fileset(at)) }) }) }),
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
                            ...Option.toArray(jscpd).map((found) => ({
                                verb: 'check',
                                tool: 'jscpd',
                                technology: 'jscpd',
                                target: {
                                    command: 'jscpd .',
                                    cache: true,
                                    inputs: found.inputs,
                                    metadata: { description: `Reports code duplicated across files ${found.file} selects`, help: { command: 'jscpd --help', example: { args: ['--changed'] } } },
                                } satisfies TargetConfiguration,
                            })),
                            ...Option.toArray(rootOxlint).map((data) => ({
                                verb: 'fix',
                                merge: true,
                                technology: 'oxlint',
                                target: {
                                    executor: nxExecutor('run'),
                                    options: { commands: [[...context.exec().split(/\s+/u).filter(String.isNonEmpty), 'oxlint', ...Array.fromNullishOr(context.options.oxlintConfig).flatMap((config) => ['-c', config]), '--fix', ...unowned]], cwd: '.' },
                                    dependsOn: rootDeps.dependsOn,
                                    inputs: joinInputs(data.inputs),
                                    metadata: { description: 'Applies oxlint fixes to files outside every other TypeScript project', help: data.help },
                                } satisfies TargetConfiguration,
                            })),
                            {
                                verb: 'upgrade',
                                tool: manager,
                                technology: manager,
                                target: {
                                    executor: executor('upgrade'),
                                    options: {
                                        supported: context.options.supported,
                                        lock: row.lock.map(Array.prepend(manager)),
                                        unscripted: Array.fromNullishOr((manager === 'yarn' && (existsSync(join(workspaceRoot, '.yarnrc.yml')) || existsSync(join(workspaceRoot, '.yarn'))) ? undefined : '--ignore-scripts') ?? row.unscripted),
                                        pending: row.pending.map(Array.prepend(manager)),
                                    },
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
                                ...Option.toArray(stylelintConfig),
                                ...Option.toArray(rootProgram).flatMap(Struct.get('sources')),
                                ...rootDeps.sources,
                                ...Option.toArray(rootOxlint).flatMap(Struct.get('sources')),
                                ...(context.options.oxlintConfig === undefined ? oxlintManifest.pipe(Option.as(OXLINT_GLOB), Option.toArray) : [context.options.oxlintConfig]),
                                ...(Option.isSome(oxlintManifest) ? [`**/${TSCONFIG}`, SCRIPTS, ...[...tsRoots].filter((at) => at !== '.').map((at) => `!${posix.join(escapeGlob(at), '**')}`)] : []),
                            ]),
                            installed: Array.dedupe([
                                ...Option.toArray(jscpd).flatMap(Struct.get('installed')),
                                ...Option.toArray(knip).flatMap(Struct.get('installed')),
                                ...Option.toArray(rootProgram).flatMap(Struct.get('installed')),
                                ...rootDeps.installed,
                                ...Option.toArray(oxlintManifest),
                                ...Option.toArray(stylelintData).flatMap(Struct.get('installed')),
                            ]),
                        };
                    }),
                ),
                Match.orElse(
                    Effect.fnUntraced(function* () {
                        const manifest = manifestOf(root);
                        const publishable = isPublishable(manifest);
                        const platforms = (manifest.os ?? []).filter((system) => !system.startsWith('!'));
                        const hasTs = tsRoots.has(root);
                        const publint = publishable && !hasTs ? paths.findManifest('publint', join(workspaceRoot, file)) : undefined;
                        const stylelint = hasTs ? emptyStylelint : stylelintTargets(root);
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
                                              dependsOn: [targetGlob('codegen'), targetGlob('build')],
                                              cache: true,
                                              inputs: packInputs,
                                              outputs: [paths.fileset(context.options.outputPath === undefined ? root : resolveOutput(context.options.outputPath, root), '*.tgz')],
                                              metadata: { description: 'Packs the package tarball', help: { command: `${manager} pack --help`, example: { args: ['--json'] } } },
                                          } satisfies TargetConfiguration,
                                      },
                                  ]
                                : []),
                            ...(publint === undefined ? [] : [makePublintTarget(context, packInputs, Array.isReadonlyArrayNonEmpty(stylelint.targets))]),
                            ...stylelint.targets,
                            ...Option.toArray(worker).map(({ target }) => ({ verb: 'typegen', technology: 'cloudflare', target })),
                        ];
                        const technologies = [...(hasTs ? ['typescript'] : []), ...(publishable ? ['npm'] : []), ...worker.pipe(Option.as('cloudflare'), Option.toArray)];
                        return {
                            projects: {
                                [root]: {
                                    ...(publishable && { release: {} }),
                                    metadata: { ...(technologies.length > 0 && { technologies }), ...(platforms.length > 0 && { platforms }) },
                                    targets,
                                },
                            },
                            sources: Array.dedupe([escapeGlob(file), escapeGlob(posix.join(root, TSCONFIG)), escapeGlob(posix.join(root, CLOUDFLARE)), ...stylelint.sources, ...Option.toArray(worker).flatMap(Struct.get('sources')).map(escapeGlob)]),
                            installed: Array.dedupe([...Option.toArray(worker).flatMap(Struct.get('installed')), ...stylelint.installed, ...Array.fromNullishOr(publint)]),
                        };
                    }),
                ),
            );
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
