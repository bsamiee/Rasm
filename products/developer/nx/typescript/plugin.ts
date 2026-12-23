import { existsSync } from 'node:fs';
import { join, posix, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { DependencyType, detectPackageManager, escapeGlob, getPackageManagerCommand, hashArray, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getCatalogManager, getLockFileName, isRelativePath, type PackageJson } from '@nx/devkit/internal';
import { evaluate } from '@rasm/nx/evaluate';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Equal, Function, Match, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Yaml } from 'effect/encoding';
import { hashFile } from 'nx/src/native';
import { Supported } from '#/supported';
import { Tsconfig } from '#/tsconfig';
import { handle } from '#/worker';

// --- [VALUES] --------------------------------------------------------------------------

const WORKSPACE_RANGE = /^workspace:(?:(?<name>(?:@[^\/]+\/)?[^\/@]+)@)?(?<range>.+)$/v;
const WORKSPACE_ALIAS = /^workspace:(?<name>(?:@[^\/]+\/)?[^\/@]+)@/v;
const SCRIPTS = '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}';
const WORKSPACE_SOURCES = '**/*.{ts,mts,cts,js,mjs,cjs,json}';
const GENERATED_SOURCES = '**/*.{ts,tsx,mts,cts,json}';
const KNIP_COVERED = /\.(?:[cm]?[jt]sx?|json[5c]?|\{[cm]?[jt]sx?(?:,[cm]?[jt]sx?|,json[5c]?)*\})$/v;
const STYLESHEETS = '**/*.css';
const VITE_CONFIG = 'vite.config.{ts,mts,cts,js,mjs,cjs}';
const OXLINT_GLOB = '**/{.oxlintrc.json,.oxlintrc.jsonc,oxlint.config.ts,oxlint.config.mts}';

// --- [TYPES] ---------------------------------------------------------------------------

type OxlintConfig = (typeof handle.replies.oxlint.Type)['oxlint'];

const Options = Schema.Struct({
    ...Struct.Record(['outputPath', 'oxlintConfig', 'stylelintConfig', 'knipConfig', 'jscpdConfig'], Schema.optionalKey(Schema.NonEmptyString)),
    compiler: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('typescript'))),
    supported: Schema.optionalKey(Supported.Source),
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
const PnpmWorkspace = Schema.Struct({ pnpmfile: Schema.optionalKey(Schema.String) });
const decodeKnipPlugins = Schema.decodeUnknownEffect(KnipPlugins);
// Manifest target taking the modules of its executor through the spread of its inputs
const decodeExtending = Schema.decodeUnknownOption(Schema.Struct({ executor: Schema.NonEmptyString, options: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)), inputs: Schema.Array(Schema.Unknown).check(Schema.makeFilter((inputs) => inputs.includes('...'))) }));
const decodeExecutableFiles = Schema.decodeUnknownOption(Schema.Array(Schema.String));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/{${Tsconfig.file},${NxWorkspace.MANIFESTS[0]},project.json}`,
    dependencies: true,
    versionActions: '@nx/js/src/release/version-actions',
    options: Options,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, isProject, relativize, glob, executor, targetName, resolveOutput } = context;
        const evaluateConfig = <K extends keyof typeof handle.replies>(kind: K, file: string, task: object = {}) => evaluate({ worker: import.meta.resolve('#/worker'), reply: handle.replies[kind], source: { workspaceRoot, file }, task: { kind, ...task } });
        const manager = detectPackageManager(workspaceRoot);
        const managerCommands = getPackageManagerCommand(manager, workspaceRoot);
        const publishBin = managerCommands.publishArgv('{args.file}', undefined, 'registry', '{args.distTag}').command;
        const help = (words: string, ...args: readonly string[]) => Plugin.help(`${context.exec()} ${words} --help`, ...args);
        const base = join(workspaceRoot, NxWorkspace.MANIFESTS[0]);
        const owners = new Map(
            new Set(context.configFiles.values().map(posix.dirname))
                .values()
                .filter((root) => (root === '.' ? context.configFiles.includes(NxWorkspace.MANIFESTS[0]) : isProject(root)))
                .map((root) => [root, root] as const),
        );
        const tsRoots = new Set(context.configFiles.flatMap((file) => (posix.basename(file) === Tsconfig.file && owners.has(posix.dirname(file)) ? [posix.dirname(file)] : [])));
        const catalogs = getCatalogManager(workspaceRoot);
        const manifests = new Map(
            context.configFiles
                .values()
                .filter((file) => posix.basename(file) === NxWorkspace.MANIFESTS[0] && owners.has(posix.dirname(file)))
                .map((file) => [posix.dirname(file), readJsonFile<Partial<PackageJson> & { readonly os?: readonly string[] }>(join(workspaceRoot, file))] as const),
        );
        const byName = new Map(manifests.entries().flatMap(([root, manifest]) => (manifest.name === undefined ? [] : [[manifest.name, root] as const])));
        const members = new Map(
            manifests.entries().map(([root, manifest]) => {
                const names = new Set(Struct.keys(WorkspaceDependencies.fields).flatMap((section) => Record.keys(manifest[section] ?? {})));
                const linked = (section: Record.ReadonlyRecord<string, string> = {}) =>
                    Record.toEntries(section).flatMap(([key, value]) => {
                        const name = WORKSPACE_ALIAS.exec(catalogs?.resolveCatalogReference(workspaceRoot, key, value) ?? value)?.groups?.['name'] ?? key;
                        return Array.fromNullishOr(byName.get(name)).map((target) => ({ target, renamed: key !== name }));
                    });
                const required = [...linked(manifest.dependencies), ...linked(manifest.devDependencies)];
                return [root, { manifest, names, links: [...required, ...linked(manifest.optionalDependencies)], required: required.map(Struct.get('target')) }] as const;
            }),
        );
        const catalogFiles = catalogs?.getCatalogDefinitionFilePaths() ?? [];
        const readTsconfig = Tsconfig.createReader(workspaceRoot, owners, context.nxJsonConfiguration.namedInputs ?? {}, context.cacheRoot);
        const programs = new Map<string, ReturnType<typeof readTsconfig>>();
        const programOf = (root: string) => programs.getOrInsertComputed(root, (at) => readTsconfig(posix.join(at, Tsconfig.file)));
        const packHook = yield* manager === 'pnpm'
            ? NxWorkspace.decodeOptionalFile(PnpmWorkspace, NxWorkspace.MANIFESTS[1], { root: workspaceRoot, parse: Yaml.parse }).pipe(
                  Effect.map((stated) => Array.findFirst([...stated.pipe(Option.flatMapNullishOr(Struct.get('pnpmfile')), Option.toArray), '.pnpmfile.mjs', '.pnpmfile.cjs'], (file) => existsSync(join(workspaceRoot, file)))),
              )
            : Effect.succeedNone;
        const publication = Effect.fnUntraced(function* (root: string, manifest: Partial<PackageJson>) {
            const sections = Struct.keys(WorkspaceDependencies.fields).flatMap((section) =>
                Array.fromNullishOr(manifest[section]).map(
                    (held) =>
                        [
                            section,
                            Record.map(held, (stated, key) => {
                                const specifier = catalogs?.resolveCatalogReference(workspaceRoot, key, stated) ?? stated;
                                const { name, range } = WORKSPACE_RANGE.exec(specifier)?.groups ?? {};
                                const version = manifests.get(byName.get(name ?? key) ?? '')?.version;
                                const pinned = range === undefined || version === undefined ? specifier : `${range.replace('*', '')}${/^[*^~]$/v.test(range) ? version : ''}`;
                                return name === undefined ? pinned : `npm:${name}@${pinned}`;
                            }),
                        ] as const,
                ),
            );
            const resolvedManifest = { ...manifest, ...Record.fromEntries(sections) };
            const { manifest: packed, loaded } = yield* Option.match(packHook, { onNone: () => Effect.succeed({ manifest: resolvedManifest, loaded: Array.empty<string>() }), onSome: (file) => evaluateConfig('pack', file, { manifest: resolvedManifest, directory: join(workspaceRoot, root) }) });
            const stated = new Map(Object.entries(manifest));
            return { published: Record.filter<string, unknown>(packed, (value, field) => !Equal.equals(value, stated.get(field))), loaded };
        });
        const expand = (root: string) =>
            UndefinedOr.map(members.get(root), ({ manifest, names, links }) => {
                const program = tsRoots.has(root) ? Result.getSuccess(programOf(root)) : Option.none();
                const closure = root === '.' ? [] : Array.dedupe([...Reach.from([root], (from) => members.get(from)?.required ?? []), ...Option.toArray(program).flatMap(Struct.get('reached'))]);
                const restrictions = closure.flatMap((at) => Array.fromNullishOr(members.get(at)?.manifest.os));
                const platforms = NxWorkspace.Platform.literals.filter((system) => restrictions.every((os) => !os.includes(`!${system}`) && (os.includes(system) || os.every((entry) => entry.startsWith('!')))));
                return {
                    manifest,
                    names,
                    platforms,
                    foreign: !platforms.some((system) => system === platform),
                    publishable: manifest.version !== undefined && manifest.private !== true,
                    sources: [...catalogFiles, ...closure.map((at) => escapeGlob(posix.join(at, NxWorkspace.MANIFESTS[0]))), ...Option.toArray(program).flatMap(Struct.get('sources'))],
                    edges: Array.dedupe(links.filter(Struct.get('renamed')).map(Struct.get('target'))).map((target) => ({ source: root, target, type: DependencyType.implicit }) as const),
                };
            });
        const summaries = new Map<string, ReturnType<typeof expand>>();
        const memberOf = (root: string) => summaries.getOrInsertComputed(root, expand);
        const rootMissed = missed.includes(NxWorkspace.MANIFESTS[0]);
        const missedTsconfigs = Array.dedupe([...missed.filter((file) => posix.basename(file) === Tsconfig.file && owners.has(posix.dirname(file))), ...(rootMissed && tsRoots.has('.') ? [Tsconfig.file] : [])]);

        yield* Array.match(missedTsconfigs, {
            onEmpty: () => Effect.void,
            onNonEmpty: (configs) => (NxWorkspace.findManifest(context.options.compiler, resolve(workspaceRoot, Array.headNonEmpty(configs))) === undefined ? Effect.fail(new Cause.UnknownError(undefined, `${context.options.compiler} does not resolve in ${workspaceRoot}`)) : Effect.void),
        });
        const oxlintManifest = Array.isReadonlyArrayNonEmpty(missedTsconfigs) || rootMissed ? Option.fromUndefinedOr(NxWorkspace.findManifest('oxlint', base)) : Option.none();
        const stylelintConfig = Option.filter(Option.fromUndefinedOr(context.options.stylelintConfig), (config) => existsSync(join(workspaceRoot, config)));
        const stylelintManifest = Option.all({ manifest: Option.fromUndefinedOr(NxWorkspace.findManifest('stylelint', base)), config: stylelintConfig });
        const programsOutsideRoot = [...tsRoots].filter((root) => root !== '.');
        const [discovered, scanned, cssDiscovered] = yield* Effect.all(
            [
                Option.map(oxlintManifest, () => UndefinedOr.match(context.options.oxlintConfig, { onUndefined: () => glob([OXLINT_GLOB]), onDefined: (config) => Effect.sync(() => [[config].filter((at) => existsSync(join(workspaceRoot, at)))]) })).pipe(Effect.transposeOption),
                (rootMissed ? oxlintManifest : Option.none()).pipe(
                    Option.map(() =>
                        glob(
                            [SCRIPTS],
                            programsOutsideRoot.map((root) => posix.join(escapeGlob(root), '**')),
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
                const { specifiers, loaded } = yield* evaluateConfig('stylelint', config);
                const graph = Plugin.imports({ workspaceRoot, file: config, files: loaded, specifiers: ['stylelint', ...specifiers] });
                const covered = graph.workspace.map(({ root }) => posix.join(escapeGlob(root), WORKSPACE_SOURCES));
                const files = Array.dedupe([config, ...loaded]).filter((at) => !covered.some((sources) => posix.matchesGlob(at, sources)));
                return {
                    config,
                    modules: Array.dedupe([config, ...loaded]),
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
        const link = (file: string, node: OxlintConfig, loaded: readonly string[]) => {
            const resolvePlugins = (entries: OxlintConfig['jsPlugins']) => {
                const [local, specifiers] = Array.partition(entries ?? [], (entry) => {
                    const spec = Predicate.isString(entry) ? entry : entry.specifier;
                    return isRelativePath(spec) ? Result.succeed(posix.join(posix.dirname(file), spec)) : Result.fail(spec);
                });
                const { workspace, packages, installed } = Plugin.imports({ workspaceRoot, file, specifiers });
                return { local, workspace: workspace.map(Struct.get('root')), packages, installed };
            };
            const top = resolvePlugins(node.jsPlugins);
            const overrides = (node.overrides ?? []).flatMap((override) => ((override.jsPlugins?.length ?? 0) > 0 ? [{ files: override.files, ...resolvePlugins(override.jsPlugins) }] : []));
            return { ...top, files: [...loaded, ...top.local], overrides, ...node.options };
        };
        const walk = (file: string, seen: ReadonlySet<string>, inline?: OxlintConfig): Effect.Effect<readonly ReturnType<typeof link>[], Error> =>
            Effect.gen(function* () {
                const { oxlint, loaded } =
                    inline === undefined
                        ? yield* /\.jsonc?$/v.test(file)
                              ? Effect.try({ try: (): unknown => readJsonFile(join(workspaceRoot, file)), catch: (cause) => new Cause.UnknownError(cause, `${file} does not parse as an oxlint configuration`) }).pipe(
                                    Effect.flatMap((input) => handle.decodeOxlint({ oxlint: input })),
                                    Effect.map((reply) => ({ ...reply, loaded: [file] })),
                                )
                              : evaluateConfig('oxlint', file)
                        : { oxlint: inline, loaded: [] };
                const bases = yield* Effect.forEach((oxlint.extends ?? []).toReversed(), (parent) => {
                    const external = Predicate.isString(parent);
                    const path = external ? posix.join(posix.dirname(file), parent) : file;
                    return external && seen.has(path) ? Effect.succeed([]) : walk(path, external ? seen.union(new Set([path])) : seen, external ? undefined : parent);
                });
                return [link(file, oxlint, loaded), ...bases.flat()];
            });
        const governing = yield* Effect.forEach(Option.getOrElse(discovered, Array.empty).flat(), (config) =>
            walk(config, new Set([config])).pipe(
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

        const recipe = Array.fromNullishOr(context.options.supported).map(() => ({ json: NxWorkspace.fileset(NxWorkspace.MANIFESTS[0]), fields: ['scripts.prepare'] }));
        const compilerInputs = [...recipe, { externalDependencies: [context.options.compiler] }];
        const descendants = Map.groupBy(
            owners.keys().flatMap((child) => NxWorkspace.ancestors(child).map((parent) => ({ child, parent }))),
            Struct.get('parent'),
        );
        const emptyStylelint = { check: Option.none<Plugin['TargetRow']>(), fix: Option.none<Plugin['TargetRow']>(), sources: Array.empty<string>(), installed: Array.empty<string>() };
        const stylelintTargets = (root: string) =>
            Option.match(root !== '.' && cssRoots.has(root) ? stylelintData : Option.none(), {
                onNone: () => ({ ...emptyStylelint, sources: Option.isSome(stylelintData) && root !== '.' ? [posix.join(escapeGlob(root), STYLESHEETS)] : Array.empty<string>() }),
                onSome: ({ config, modules, staticInputs, staticSources, staticExternal, dynamic, installed, help: stylelintHelp }) => {
                    const nested = (descendants.get(root) ?? []).map(({ child }) => posix.relative(root, child));
                    const themeConfig = posix.join(root, 'theme.config.ts');
                    const hasThemeConfig = existsSync(join(workspaceRoot, themeConfig));
                    const member = memberOf(root);
                    const matched = dynamic.filter(({ name }) => member?.manifest.name === name || member?.names.has(name) === true);
                    const extra = hasThemeConfig ? Plugin.imports({ workspaceRoot, file: themeConfig }) : { workspace: matched.flatMap(Struct.get('workspace')), packages: matched.flatMap(Struct.get('packages')), installed: matched.flatMap(Struct.get('installed')) };
                    const extraRoots = Array.dedupe(extra.workspace.map(Struct.get('root')));
                    const inputs = Plugin.joinInputs([
                        posix.join('{projectRoot}', STYLESHEETS),
                        `^${posix.join('{projectRoot}', STYLESHEETS)}`,
                        ...(hasThemeConfig ? [posix.join('{projectRoot}', posix.relative(root, themeConfig))] : []),
                        ...staticInputs,
                        ...extraRoots.map((depRoot) => NxWorkspace.fileset(depRoot, WORKSPACE_SOURCES)),
                        { externalDependencies: [...staticExternal, ...extra.packages] },
                    ]);
                    const reads = context.generated([...modules, ...(hasThemeConfig ? [themeConfig] : [])]);
                    const baseArgs = ['stylelint', '--config', posix.relative(root, config), ...nested.flatMap((child) => ['--ignore-pattern', `${child}/**`])];
                    const env = { NODE_OPTIONS: '--throw-deprecation' };
                    return {
                        check: Option.some<Plugin['TargetRow']>({
                            verb: 'check',
                            merge: true,
                            technology: 'stylelint',
                            target: {
                                executor: context.nxExecutor('run'),
                                options: { commands: [[...baseArgs, STYLESHEETS]], cwd: root, env },
                                dependsOn: ['...', targetName('codegen'), ...reads.dependsOn],
                                cache: true,
                                inputs,
                                metadata: { description: 'Checks project stylesheets with Stylelint', help: stylelintHelp },
                            },
                        }),
                        fix: Option.some<Plugin['TargetRow']>({
                            verb: 'fix',
                            merge: true,
                            technology: 'stylelint',
                            target: { executor: context.nxExecutor('run'), options: { commands: [[...baseArgs, '--fix', STYLESHEETS]], cwd: root, env }, inputs, metadata: { description: 'Applies Stylelint fixes to project stylesheets', help: stylelintHelp } },
                        }),
                        sources: [posix.join(escapeGlob(root), STYLESHEETS), escapeGlob(themeConfig), ...reads.sources, ...staticSources, ...extraRoots.map((depRoot) => posix.join(escapeGlob(depRoot), WORKSPACE_SOURCES))],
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
                                { externalDependencies: Array.dedupe(['oxlint', ...backends, ...Array.fromNullishOr(context.options.supported?.package), ...held.flatMap(Struct.get('packages')), ...activeOverrides.flatMap(Struct.get('packages'))]) },
                                ...recipe,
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
            spec: { readonly dependsOn: NonNullable<TargetConfiguration['dependsOn']>; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly fixDescription: string; readonly fixesShared: boolean },
        ): readonly Plugin['TargetRow'][] => [
            { verb: 'check', merge: true, technology: 'oxlint', target: { executor: '@nx/oxlint:lint', weight: context.cores, options: data.options, dependsOn: spec.dependsOn, cache: true, inputs: spec.inputs, metadata: { description: 'Checks Oxlint rules', help: data.help } } },
            { verb: 'fix', merge: spec.fixesShared, technology: 'oxlint', target: { executor: '@nx/oxlint:lint', weight: context.cores, options: { fix: true, ...data.options }, dependsOn: spec.dependsOn, inputs: spec.inputs, metadata: { description: spec.fixDescription, help: data.help } } },
        ];

        const tarball = (root: string, { name = posix.basename(root) }: Partial<PackageJson>) => posix.join(context.options.outputPath === undefined ? root : resolveOutput(context.options.outputPath, root), `${NxWorkspace.slug(name)}.tgz`);
        const publintRow = (root: string, manifest: Partial<PackageJson>): Plugin['TargetRow'] => ({
            verb: 'check',
            merge: true,
            technology: 'publint',
            target: {
                executor: context.nxExecutor('run'),
                options: { commands: [['publint', 'run', tarball(root, manifest), '--strict']] },
                dependsOn: [targetName('pack')],
                cache: true,
                inputs: [{ dependentTasksOutputFiles: '**/*.tgz' }, { externalDependencies: ['publint'] }],
                metadata: { description: 'Checks the packed tarball against package.json with publint', help: help('publint run', '--level', 'warning') },
            },
        });
        const synced = NxWorkspace.findManifest('@nx/js', base) === undefined ? {} : { syncGenerators: ['@nx/js:typescript-sync'] };
        const build = targetName('build');
        const declarations = targetName('build', 'typescript');
        const emitTarget = (root: string) => (Plugin.hasConfig(join(workspaceRoot, root), 'vite') ? declarations : build);
        const emitsOf = (roots: readonly string[]) => Record.collect(Array.groupBy(roots, emitTarget), (target, projects) => ({ projects: projects.map(NxWorkspace.projectAt), target }));
        const compilation = (root: string, { inputs, upstream }: { readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly upstream: readonly string[] }) => {
            const linked = Array.difference(Array.dedupe((members.get(root)?.links ?? []).map(Struct.get('target'))), upstream);
            const generators = [targetName('codegen'), targetName('typegen')].flatMap((target) =>
                Array.match(
                    linked.filter((at) => target in context.readDeclaredTargets(at)),
                    { onEmpty: () => [target], onNonEmpty: (projects) => [target, { projects: projects.map(NxWorkspace.projectAt), target }] },
                ),
            );
            return {
                dependsOn: ['...', ...generators, ...(upstream.length > 0 ? emitsOf(upstream) : [build, declarations].map((target) => `^${target}`))],
                inputs: [...inputs, ...[...(root === '.' ? [] : [root]), ...linked.filter((at) => !tsRoots.has(at))].map((at) => ({ dependentTasksOutputFiles: posix.join(escapeGlob(at), GENERATED_SOURCES) }))],
            };
        };
        const compileTarget = (root: string, program: { readonly programs: readonly { readonly config: string; readonly state: string }[] } & Parameters<typeof compilation>[1]) => {
            const { dependsOn, inputs } = compilation(root, program);
            return { executor: executor('build'), options: { programs: program.programs, cwd: root }, dependsOn, cache: true, inputs: Plugin.joinInputs([...inputs, ...compilerInputs]), ...synced } satisfies TargetConfiguration;
        };
        const tscCheckRow = (root: string, program: Parameters<typeof compileTarget>[1]): Plugin['TargetRow'] => ({ verb: 'check', merge: true, technology: 'typescript', target: { ...compileTarget(root, program), metadata: { description: 'Checks TypeScript types', help: help('tsc', '--extendedDiagnostics') } } });

        const handleNode = {
            unregistered: (file: string, root: string) => Effect.succeed(context.unregistered(root, [escapeGlob(file)])),
            foreignTsconfig: (file: string, root: string) => Effect.succeed({ sources: [escapeGlob(file), ...(memberOf(root)?.sources ?? [])] }),
            tsconfig: Effect.fnUntraced(function* (_file: string, root: string) {
                const program = yield* Effect.fromResult(programOf(root));
                const activeSub = root !== '.' && program.programs.length > 0;
                const emitting = program.outputs.length > 0;
                const member = memberOf(root);
                const manifest = member?.manifest;
                const published = root !== '.' && member?.publishable === true;
                const publint = published ? NxWorkspace.findManifest('publint', join(workspaceRoot, root, NxWorkspace.MANIFESTS[0])) : undefined;
                const linted = activeSub ? Option.flatMap(linter, (forProject) => forProject(root)) : Option.none();
                const stylelint = stylelintTargets(root);
                const compiled = compileTarget(root, program);
                const products = posix.join(context.cacheRoot, 'tsc', root, 'products.json');
                const targets: readonly Plugin['TargetRow'][] = [
                    ...(emitting
                        ? [
                              {
                                  name: emitTarget(root),
                                  technology: 'typescript',
                                  target: {
                                      ...compiled,
                                      options: { ...compiled.options, emit: { compiler: context.options.compiler, products } },
                                      outputs: [...program.outputs, products].map((at) => posix.join('{workspaceRoot}', at)),
                                      metadata: { description: 'Emits JavaScript and declarations, type-checking every program it builds and removing files earlier builds alone emitted', help: help('tsc', '--listEmittedFiles') },
                                  },
                              } satisfies Plugin['TargetRow'],
                              { verb: 'check', target: { dependsOn: ['...', emitTarget(root)] } } satisfies Plugin['TargetRow'],
                          ]
                        : []),
                    ...(emitting && published ? [{ verb: 'pack', target: { dependsOn: ['...', emitTarget(root)] } } satisfies Plugin['TargetRow']] : []),
                    ...(activeSub && !emitting ? [tscCheckRow(root, program)] : []),
                    ...Option.toArray(linted).flatMap((data) =>
                        oxlintRows(data, { dependsOn: compiled.dependsOn, inputs: Plugin.joinInputs([...compilation(root, program).inputs, ...program.configs, ...data.inputs]), fixDescription: 'Applies oxlint fixes to files of the project folder', fixesShared: Option.isSome(stylelint.fix) }),
                    ),
                    ...(publint !== undefined && manifest !== undefined ? [publintRow(root, manifest)] : []),
                    ...Option.toArray(stylelint.check),
                    ...Option.toArray(stylelint.fix),
                ];
                return {
                    ...(Array.isReadonlyArrayNonEmpty(targets) && {
                        projects: {
                            [root]: {
                                ...(member === undefined && { metadata: { technologies: ['typescript'] } }),
                                targets,
                                ...(activeSub && { clean: { cachePatterns: program.programs.map(({ state }) => `${escapeGlob(state)}{,.json}`), metadata: { description: 'Under configuration cache, removes the build information of its TypeScript programs' } } }),
                            },
                        },
                    }),
                    sources: Array.dedupe([...program.sources, ...(member?.sources ?? []), ...Option.toArray(linted).flatMap(Struct.get('sources')), ...(context.options.oxlintConfig === undefined && Option.isSome(linted) ? [OXLINT_GLOB] : []), ...stylelint.sources]),
                    listings: Array.dedupe([posix.join(escapeGlob(root), `**/{${NxWorkspace.MANIFESTS[0]},${Tsconfig.file},project.json}`), ...[root, ...program.upstream].map((at) => posix.join(escapeGlob(at), VITE_CONFIG)), ...overrideGlobs]),
                    installed: Array.dedupe([...program.installed, ...Option.toArray(linted).flatMap(Struct.get('installed')), ...stylelint.installed, ...Array.fromNullishOr(publint)]),
                };
            }),
            manifestedProject: (file: string, root: string) => Effect.succeed({ sources: [escapeGlob(file)], listings: [escapeGlob(posix.join(root, NxWorkspace.MANIFESTS[0]))] }),
            rootManifest: Effect.fnUntraced(function* () {
                const jscpd = yield* UndefinedOr.match(context.options.jscpdConfig, {
                    onUndefined: () => Effect.succeedNone,
                    onDefined: (config) =>
                        NxWorkspace.decodeOptionalFile(JscpdJson, config, { root: workspaceRoot }).pipe(
                            Effect.map(
                                Option.map(({ pattern, ignore = [] }): Plugin['TargetRow'] => ({
                                    verb: 'check',
                                    merge: true,
                                    technology: 'jscpd',
                                    target: {
                                        executor: context.nxExecutor('run'),
                                        weight: context.cores,
                                        options: { commands: [['jscpd', '--config', config, '.']] },
                                        cache: true,
                                        inputs: [posix.join('{workspaceRoot}', pattern ?? '**/*'), ...ignore.map((ignored) => posix.join('!{workspaceRoot}', ignored)), NxWorkspace.fileset(config), { runtime: 'jscpd --version' }],
                                        metadata: { description: 'Checks duplicated code jscpd selects', help: Plugin.help('jscpd --help', '--min-lines', '5') },
                                    },
                                })),
                            ),
                        ),
                });
                const [workspaces, foreign] = Array.partition(
                    manifests.entries().flatMap(([root, { name }]) => (root === '.' || name === undefined ? [] : [{ root, name }])),
                    (workspace) => (memberOf(workspace.root)?.foreign === true ? Result.fail(`!${workspace.name}`) : Result.succeed(workspace)),
                );
                const compiled = yield* Effect.forEach(
                    workspaces.filter(({ root }) => tsRoots.has(root)),
                    ({ root }) => Effect.fromResult(programOf(root)).pipe(Effect.map((program) => ({ root, program }))),
                );
                const declaring = compiled.flatMap(({ root, program }) => (Array.isReadonlyArrayNonEmpty(program.outputs) && Record.keys({ ...manifests.get(root)?.dependencies, ...manifests.get(root)?.devDependencies }).some((name) => !Record.has(manifests.get(root)?.peerDependencies ?? {}, name)) ? [root] : []));
                const rootManifest = manifests.get('.');
                const allWorkspaceDeps = new Set(members.values().flatMap(Struct.get('names')));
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
                                        merge: true,
                                        technology: 'knip',
                                        target: {
                                            executor: context.nxExecutor('run'),
                                            options: { commands: [['knip', '--cache', '--cache-location', posix.join(context.cacheRoot, 'knip'), ...Array.fromNullishOr(context.options.knipConfig).flatMap((at) => ['--config', at]), ...foreign.flatMap((w) => ['--workspace', w])]] },
                                            dependsOn: [...['codegen', 'typegen'].map((verb) => ({ projects: ['tag:npm:*', ...foreign], target: targetName(verb) })), ...emitsOf(declaring)],
                                            cache: true,
                                            inputs: [
                                                '{workspaceRoot}/**/*.{js,mjs,cjs,jsx,ts,tsx,mts,cts,json,jsonc,json5}',
                                                ...extraGlobs,
                                                ...(posix.matchesGlob(context.options.knipConfig ?? '', SCRIPTS) ? [posix.join('{workspaceRoot}', STYLESHEETS)] : []),
                                                ...Array.dedupe([...Array.fromNullishOr(context.options.knipConfig), ...catalogFiles, getLockFileName(manager)]).map((at) => NxWorkspace.fileset(at)),
                                                { dependentTasksOutputFiles: GENERATED_SOURCES },
                                                { externalDependencies: ['knip'] },
                                            ],
                                            metadata: { description: 'Checks workspace knip analysis', help: help('knip', '--production') },
                                        },
                                    } satisfies Plugin['TargetRow'],
                                });
                            }),
                        ),
                });
                const rootProgram = tsRoots.has('.') ? yield* programOf('.').pipe(Effect.fromResult, Effect.asSome) : Option.none();
                const rootOxlint = Option.flatMap(linter, (forProject) => forProject('.'));
                const replacements = yield* Effect.forEach(
                    Array.fromNullishOr(context.options.supported),
                    Effect.fnUntraced(function* (source) {
                        const { version, files } = yield* Supported.replaced(source, [...(memberOf('.')?.names ?? [])], base);
                        const packageName = posix.join(source.package, 'replacements');
                        const name = `npm:${packageName}` as const;
                        return {
                            node: {
                                type: 'npm' as const,
                                name,
                                data: {
                                    packageName,
                                    version,
                                    hash: hashArray(
                                        Array.sort(
                                            Array.flatMapNullishOr(files, ({ file }) => hashFile(file)),
                                            Order.String,
                                        ),
                                    ),
                                },
                            },
                            edges: [{ source: name, target: `npm:${source.package}` }, ...Array.dedupe(files.map(Struct.get('dependency'))).map((tool) => ({ source: `npm:${tool}`, target: name }))].map((edge) => ({ ...edge, type: DependencyType.static }) as const),
                            installed: files.map(Struct.get('file')),
                        };
                    }),
                );
                const rootCompilation = compilation(
                    '.',
                    Option.getOrElse(rootProgram, () => ({ inputs: [], upstream: [] })),
                );
                return {
                    projects: {
                        '.': {
                            metadata: { technologies: ['typescript', manager] },
                            targets: [
                                ...Option.filter(rootProgram, ({ programs: held, outputs }) => held.length > 0 && outputs.length === 0).pipe(
                                    Option.map((program) => tscCheckRow('.', program)),
                                    Option.toArray,
                                ),
                                ...Option.toArray(rootOxlint).flatMap((data) => oxlintRows(data, { dependsOn: rootCompilation.dependsOn, inputs: Plugin.joinInputs([...rootCompilation.inputs, ...data.inputs]), fixDescription: 'Applies oxlint fixes to files outside every other TypeScript project', fixesShared: true })),
                                ...Option.match(knip, { onNone: Array.empty, onSome: ({ row }) => [row] }),
                                ...Option.toArray(jscpd),
                                context.upgrade({
                                    technology: manager,
                                    options: {
                                        commands: [
                                            {
                                                executor: executor('upgrade'),
                                                options: { ...(context.options.supported !== undefined && { supported: context.options.supported }), ...(context.options.aligned !== undefined && { aligned: context.options.aligned }), lock: [...(manager === 'pnpm' ? [] : [[manager, 'install']]), [manager, 'dedupe']] },
                                            },
                                        ],
                                    },
                                    inputs: [],
                                    description: `Upgrades exact dependency pins and updates the ${manager} lockfile`,
                                    help: `${context.exec()} nx run --help`,
                                }),
                            ],
                            ...(Option.isSome(knip) && { clean: { cachePatterns: [posix.join(context.cacheRoot, 'knip')] } }),
                        },
                    },
                    externalNodes: Record.fromIterableWith(replacements, ({ node }) => [node.name, node]),
                    edges: replacements.flatMap(Struct.get('edges')),
                    sources: Array.dedupe([
                        NxWorkspace.MANIFESTS[0],
                        ...catalogFiles,
                        Tsconfig.file,
                        ...Array.fromNullishOr(context.options.jscpdConfig),
                        `*/**/${NxWorkspace.MANIFESTS[0]}`,
                        ...Array.fromNullishOr(context.options.knipConfig),
                        ...Option.toArray(stylelintConfig),
                        ...Option.toArray(rootProgram).flatMap(Struct.get('sources')),
                        ...compiled.flatMap(({ program }) => program.sources),
                        ...workspaces.map(({ root }) => escapeGlob(posix.join(root, 'project.json'))),
                        ...Option.toArray(rootOxlint).flatMap(Struct.get('sources')),
                        ...(context.options.oxlintConfig === undefined ? oxlintManifest.pipe(Option.as(OXLINT_GLOB), Option.toArray) : [context.options.oxlintConfig]),
                    ]),
                    listings: Array.dedupe(['.github/workflows/*.{yml,yaml}', `**/${VITE_CONFIG}`, ...(Option.isSome(oxlintManifest) ? [`**/${Tsconfig.file}`, SCRIPTS] : [])]),
                    installed: Array.dedupe([
                        ...Option.toArray(knip).flatMap(Struct.get('installed')),
                        ...Option.toArray(rootProgram).flatMap(Struct.get('installed')),
                        ...Option.toArray(oxlintManifest),
                        ...Option.toArray(stylelintData).flatMap(Struct.get('installed')),
                        ...replacements.flatMap(Struct.get('installed')),
                    ]),
                };
            }),
            project: Effect.fnUntraced(function* (file: string, root: string) {
                const member = memberOf(root);
                const manifest = member?.manifest;
                const publishable = member?.publishable === true;
                const buildFiles = decodeExecutableFiles(manifest?.publishConfig?.['executableFiles'])
                    .pipe(Option.getOrElse(Array.empty<string>))
                    .map((at) => posix.join(root, at));
                const hasTs = tsRoots.has(root);
                const publint = publishable && !hasTs ? NxWorkspace.findManifest('publint', join(workspaceRoot, file)) : undefined;
                const harnessEntry = Option.fromUndefinedOr(context.options.benchHarness).pipe(
                    Option.filter((harness) => member?.names.has(harness.package) === true),
                    Option.map(Struct.get('entry')),
                );
                const harness = yield* harnessEntry.pipe(
                    Option.filter((entry) => existsSync(join(workspaceRoot, root, entry))),
                    Option.map((entry) => evaluateConfig('bench', posix.join(root, entry)).pipe(Effect.map((declared) => ({ entry, ...declared })))),
                    Effect.transposeOption,
                );
                const stylelint = hasTs ? emptyStylelint : stylelintTargets(root);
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
                const archive = tarball(root, manifest ?? {});
                const { published, loaded: hooked } = yield* publishable && manifest !== undefined ? publication(root, manifest) : Effect.succeed({ published: {}, loaded: Array.empty<string>() });
                const targets: readonly Plugin['TargetRow'][] = [
                    ...(publishable
                        ? [
                              {
                                  verb: 'pack',
                                  release: true,
                                  technology: 'npm',
                                  target: {
                                      executor: executor('pack'),
                                      options: { outputPath: archive, published },
                                      dependsOn: ['...', targetName('codegen')],
                                      cache: true,
                                      inputs: Plugin.joinInputs([
                                          ...['package.json', '{README,LICENSE,LICENCE}*', ...(manifest?.files ?? ['**/*']).flatMap((entry) => [...(entry.startsWith('!') ? [] : [posix.normalize(entry)]), ...(escapeGlob(entry) === entry ? [posix.join(entry, '**/*')] : [])])].map((entry) =>
                                              posix.join('{projectRoot}', entry),
                                          ),
                                          posix.join('{workspaceRoot}', '{LICENSE,LICENCE}*'),
                                          { dependentTasksOutputFiles: '**/*' },
                                          { runtime: `${manager} --version` },
                                          { externalDependencies: [] },
                                      ]),
                                      outputs: [NxWorkspace.fileset(archive)],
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
                    ...Record.toEntries(context.readDeclaredTargets(root)).flatMap(([name, declared]) => Option.toArray(decodeExtending(declared)).map(({ executor: stated, options = {} }) => ({ name, technology: null, target: { executor: stated, options, inputs: [{ externalDependencies: [] }] } }))),
                    ...(publint !== undefined && manifest !== undefined ? [publintRow(root, manifest)] : []),
                    ...Option.toArray(stylelint.check),
                    ...Option.toArray(stylelint.fix),
                    ...worker.pipe(
                        Option.map(({ target }) => ({ verb: 'typegen', technology: 'cloudflare', target })),
                        Option.toArray,
                    ),
                    ...Option.toArray(harness).map(({ entry, modes }) =>
                        Plugin.bench(context, {
                            executor: context.nxExecutor('run'),
                            description: `Measures the suites of benchmark harness ${entry} against the merge base`,
                            help: `node ${entry} --help`,
                            options: { commands: [['node', entry]], cwd: root },
                            configurations: Record.fromIterableWith(modes, (mode) => [mode, { commands: [['node', entry, `--mode=${mode}`]] }]),
                        }),
                    ),
                ];
                const technologies = [...(hasTs && manifest !== undefined ? ['typescript'] : []), ...(publishable ? ['npm'] : []), ...worker.pipe(Option.as('cloudflare'), Option.toArray)];
                return {
                    ...((manifest !== undefined || Array.isReadonlyArrayNonEmpty(targets)) && {
                        projects: { [root]: { ...(publishable && { release: {} }), metadata: { ...(technologies.length > 0 && { technologies }), ...(member !== undefined && { platforms: member.platforms }), ...(buildFiles.length > 0 && { buildFiles }) }, targets } },
                    }),
                    edges: member?.edges ?? [],
                    sources: Array.dedupe([
                        escapeGlob(file),
                        ...hooked.map(escapeGlob),
                        ...(member === undefined ? [] : [escapeGlob(posix.join(root, Tsconfig.file)), ...member.sources]),
                        escapeGlob(cloudflare),
                        ...stylelint.sources,
                        ...Option.toArray(worker).flatMap(({ sources }) => sources.map(escapeGlob)),
                        ...Option.toArray(harness).flatMap(({ loaded }) => loaded.map(escapeGlob)),
                    ]),
                    listings: [...Option.toArray(harnessEntry).map((entry) => escapeGlob(posix.join(root, entry))), ...(publishable ? ['.pnpmfile.{mjs,cjs}'] : [])],
                    installed: Array.dedupe([...Option.toArray(worker).flatMap(Struct.get('installed')), ...stylelint.installed, ...Array.fromNullishOr(publint)]),
                };
            }),
        };
        return (file: string) => {
            const root = posix.dirname(file);
            const member = memberOf(root);
            return Match.value({ registered: owners.has(root), name: posix.basename(file), root, manifested: member !== undefined, foreign: member?.foreign }).pipe(
                Match.when({ registered: false }, () => handleNode.unregistered),
                Match.when({ name: Tsconfig.file, foreign: true }, () => handleNode.foreignTsconfig),
                Match.when({ name: Tsconfig.file }, () => handleNode.tsconfig),
                Match.when({ name: 'project.json', manifested: true }, () => handleNode.manifestedProject),
                Match.when({ root: '.', name: NxWorkspace.MANIFESTS[0] }, () => handleNode.rootManifest),
                Match.orElse(() => handleNode.project),
            )(file, root);
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
