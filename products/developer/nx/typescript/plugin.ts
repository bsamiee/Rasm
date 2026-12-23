import { existsSync } from 'node:fs';
import { extname, join, posix, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { DependencyType, detectPackageManager, escapeGlob, getPackageManagerCommand, hashArray, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getCatalogManager, getLockFileName, isRelativePath, type PackageJson, readFileIfExisting, readTsConfigWithoutFiles } from '@nx/devkit/internal';
import { evaluate } from '@rasm/nx/evaluate';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Function, Match, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Yaml } from 'effect/encoding';
import { hashFile } from 'nx/src/native';
import { Supported } from '#/supported';
import { handle } from '#/worker';

// --- [VALUES] --------------------------------------------------------------------------

const WORKSPACE_ALIAS = /^workspace:(?<name>(?:@[^\/]+\/)?[^\/@]+)@/v;
const MANIFESTS = `**/{${NxWorkspace.MANIFESTS[0]},project.json}`;
const SCRIPTS = '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}';
const TYPED_SOURCES = '**/*.{ts,tsx,mts,cts}';
const WORKSPACE_SOURCES = '**/*.{ts,mts,cts,js,mjs,cjs,json}';
const GENERATED_SOURCES = '**/*.{ts,tsx,mts,cts,json}';
const SOLUTION = 'tsconfig.json';
const KNIP_COVERED = /\.(?:[cm]?[jt]sx?|json[5c]?|\{[cm]?[jt]sx?(?:,[cm]?[jt]sx?|,json[5c]?)*\})$/v;
const STYLESHEETS = '**/*.css';
const PNPM_HOOKS = ['.pnpmfile.mjs', '.pnpmfile.cjs'];
const OXLINT_GLOB = '**/{.oxlintrc.json,.oxlintrc.jsonc,oxlint.config.ts,oxlint.config.mts}';

// --- [TYPES] ---------------------------------------------------------------------------

type OxlintConfig = (typeof handle.replies.oxlint.Type)['oxlint'];

const Options = Schema.Struct({
    ...Struct.Record(['outputPath', 'oxlintConfig', 'stylelintConfig', 'knipConfig', 'jscpdConfig'], Schema.optionalKey(Schema.NonEmptyString)),
    compiler: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('typescript'))),
    outDir: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('dist'))),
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
const PnpmWorkspace = Schema.Struct({ pnpmfile: Schema.Union([Schema.String, Schema.Array(Schema.String)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) });
const decodeKnipPlugins = Schema.decodeUnknownEffect(KnipPlugins);
const decodeExtending = Schema.decodeUnknownOption(Schema.Struct({ executor: Schema.NonEmptyString, options: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)), inputs: Schema.Array(Schema.Unknown).check(Schema.makeFilter((inputs) => inputs.includes('...'))) }));
const decodeExecutableFiles = Schema.decodeUnknownOption(Schema.Array(Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: MANIFESTS,
    dependencies: true,
    versionActions: '@nx/js/src/release/version-actions',
    options: Options,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, isProject, relativize, glob, executor, targetName, resolveOutput } = context;
        const evaluateConfig = <K extends keyof typeof handle.replies>(kind: K, file: string) => evaluate({ worker: import.meta.resolve('#/worker'), reply: handle.replies[kind], source: { workspaceRoot, file }, task: { kind } });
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
        const readConfigs = new Set<string>();
        const host = {
            getCurrentDirectory: () => workspaceRoot,
            readFile: (at: string) => {
                readConfigs.add(resolve(workspaceRoot, at));
                return readFileIfExisting(resolve(workspaceRoot, at));
            },
        };
        const parsed = new Map<string, ReturnType<typeof readTsConfigWithoutFiles>>();
        const parse = (at: string) => parsed.getOrInsertComputed(at, () => readTsConfigWithoutFiles(at, host));
        const solution = join(workspaceRoot, SOLUTION);
        const runtimes = existsSync(solution) ? Reach.from([solution], (at) => (parse(at).projectReferences ?? []).map(({ path }) => resolve(extname(path) === '.json' ? path : join(path, SOLUTION)))) : [];
        const ambient = Array.dedupe(runtimes.flatMap((at) => parse(at).options.types ?? []));
        const [configs, installedConfigs] = Array.partition(readConfigs, (at) => Result.liftPredicate(relativize(at), NxWorkspace.isWorkspacePath, () => at));
        const typed = configs.length === 0 ? [] : (yield* glob([TYPED_SOURCES])).flat();
        const sourcesOf = Map.groupBy(typed, (file) => findProjectForPath(file, owners) ?? '.');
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
                const links = [...required, ...linked(manifest.optionalDependencies)];
                return [root, { manifest, names, links, required: required.map(Struct.get('target')), versioned: Array.dedupe([...links, ...linked(manifest.peerDependencies)].map(Struct.get('target'))) }] as const;
            }),
        );
        const catalogFiles = catalogs?.getCatalogDefinitionFilePaths() ?? [];
        const packHooks =
            manager === 'pnpm'
                ? yield* NxWorkspace.decodeOptionalFile(PnpmWorkspace, NxWorkspace.MANIFESTS[1], { root: workspaceRoot, parse: Yaml.parse }).pipe(Effect.map((stated) => [...Option.toArray(stated).flatMap(({ pnpmfile }) => pnpmfile), ...PNPM_HOOKS].filter((file) => existsSync(join(workspaceRoot, file)))))
                : [];
        const packing = Plugin.imports({ workspaceRoot, files: packHooks, follow: true });
        const packingFiles = [...catalogFiles, ...packing.files.map(relativize).filter(NxWorkspace.isWorkspacePath)];
        const expand = (root: string) =>
            UndefinedOr.map(members.get(root), ({ manifest, names, links }) => {
                const closure = root === '.' ? [] : Reach.from([root], (from) => members.get(from)?.required ?? []);
                const restrictions = closure.flatMap((at) => Array.fromNullishOr(members.get(at)?.manifest.os));
                const platforms = NxWorkspace.Platform.literals.filter((system) => restrictions.every((os) => !os.includes(`!${system}`) && (os.includes(system) || os.every((entry) => entry.startsWith('!')))));
                return {
                    manifest,
                    names,
                    platforms,
                    foreign: !platforms.some((system) => system === platform),
                    publishable: manifest.version !== undefined && manifest.private !== true,
                    sources: [...catalogFiles, ...closure.map((at) => escapeGlob(posix.join(at, NxWorkspace.MANIFESTS[0])))],
                    edges: Array.dedupe(links.filter(Struct.get('renamed')).map(Struct.get('target'))).map((target) => ({ source: root, target, type: DependencyType.implicit }) as const),
                };
            });
        const summaries = new Map<string, ReturnType<typeof expand>>();
        const memberOf = (root: string) => summaries.getOrInsertComputed(root, expand);
        const rootMissed = missed.includes(NxWorkspace.MANIFESTS[0]);
        const checked = missed.map(posix.dirname).filter((root) => sourcesOf.has(root) && memberOf(root)?.foreign !== true);
        yield* checked.length === 0 || NxWorkspace.findManifest(context.options.compiler, base) !== undefined ? Effect.void : Effect.fail(new Cause.UnknownError(undefined, `${context.options.compiler} does not resolve in ${workspaceRoot}`));
        const oxlintManifest = checked.length > 0 || rootMissed ? Option.fromUndefinedOr(NxWorkspace.findManifest('oxlint', base)) : Option.none();
        const stylelintConfig = Option.filter(Option.fromUndefinedOr(context.options.stylelintConfig), (config) => existsSync(join(workspaceRoot, config)));
        const stylelintManifest = Option.all({ manifest: Option.fromUndefinedOr(NxWorkspace.findManifest('stylelint', base)), config: stylelintConfig });
        const [discovered, scanned, cssDiscovered] = yield* Effect.all(
            [
                Option.map(oxlintManifest, () => UndefinedOr.match(context.options.oxlintConfig, { onUndefined: () => glob([OXLINT_GLOB]), onDefined: (config) => Effect.sync(() => [[config].filter((at) => existsSync(join(workspaceRoot, at)))]) })).pipe(Effect.transposeOption),
                (rootMissed ? oxlintManifest : Option.none()).pipe(
                    Option.map(() =>
                        glob(
                            [SCRIPTS],
                            Array.difference([...sourcesOf.keys()], ['.']).map((root) => posix.join(escapeGlob(root), '**')),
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
                    reads: context.generated([config, ...loaded]),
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
                onSome: ({ config, reads, staticInputs, staticSources, staticExternal, dynamic, installed, help: stylelintHelp }) => {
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
                    const generated = [reads, ...(hasThemeConfig ? [context.generated([themeConfig])] : [])];
                    const dependsOn = ['...', targetName('codegen'), ...generated.flatMap(Struct.get('dependsOn'))];
                    const baseArgs = ['stylelint', '--config', posix.relative(root, config), ...nested.flatMap((child) => ['--ignore-pattern', `${child}/**`])];
                    const env = { NODE_OPTIONS: '--throw-deprecation' };
                    return {
                        check: Option.some<Plugin['TargetRow']>({
                            verb: 'check',
                            merge: true,
                            technology: 'stylelint',
                            target: { executor: context.nxExecutor('run'), options: { commands: [[...baseArgs, STYLESHEETS]], cwd: root, env }, dependsOn, cache: true, inputs, metadata: { description: 'Checks project stylesheets with Stylelint', help: stylelintHelp } },
                        }),
                        fix: Option.some<Plugin['TargetRow']>({
                            verb: 'fix',
                            merge: true,
                            technology: 'stylelint',
                            target: { executor: context.nxExecutor('run'), options: { commands: [[...baseArgs, '--fix', STYLESHEETS]], cwd: root, env }, dependsOn, inputs, metadata: { description: 'Applies Stylelint fixes to project stylesheets', help: stylelintHelp } },
                        }),
                        sources: [posix.join(escapeGlob(root), STYLESHEETS), escapeGlob(themeConfig), ...generated.flatMap(Struct.get('sources')), ...staticSources, ...extraRoots.map((depRoot) => posix.join(escapeGlob(depRoot), WORKSPACE_SOURCES))],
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
                        const nestedProjectRoots = root === '.' ? [] : (descendants.get(root) ?? []).flatMap(({ child }) => (sourcesOf.has(child) ? [child] : []));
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
        const producing = (roots: readonly string[], verb: string) =>
            Array.match(
                roots.filter((at) => memberOf(at)?.foreign !== true && targetName(verb) in context.readDeclaredTargets(at)),
                { onEmpty: Array.empty<{ readonly projects: string[]; readonly target: string }>, onNonEmpty: (held) => [{ projects: held.map(NxWorkspace.projectAt), target: targetName(verb) }] },
            );
        const typedRows = (root: string) => {
            const reads = context.generated(sourcesOf.get(root) ?? []);
            const generators = reads.dependsOn.flatMap(({ projects }) => projects.flatMap((name) => Array.fromNullishOr(byName.get(name))));
            const linked = Array.dedupe((members.get(root)?.links ?? []).map(Struct.get('target'))).filter((at) => at !== root && sourcesOf.has(at) && memberOf(at)?.foreign !== true);
            const publishes = (at: string) => at !== '.' && memberOf(at)?.publishable === true;
            const upstream = Record.toEntries(Array.groupBy(linked, (at) => (publishes(at) ? targetName('build') : targetName('check', 'typescript')))).map(([held, projects]) => ({ projects: projects.map(NxWorkspace.projectAt), target: held }));
            const target = {
                weight: 1,
                dependsOn: ['...', targetName('codegen'), targetName('typegen'), ...producing(Array.difference(generators, [root]), 'codegen'), ...producing(linked, 'typegen'), ...upstream],
                cache: true,
                inputs: Plugin.joinInputs([
                    ...[SCRIPTS, '**/*.json'].map((files) => posix.join('{projectRoot}', files)),
                    `^${posix.join('{projectRoot}', '**/*.d.{ts,mts,cts}')}`,
                    `^${'manifest' in (context.nxJsonConfiguration.namedInputs ?? {}) ? 'manifest' : posix.join('{projectRoot}', NxWorkspace.MANIFESTS[0])}`,
                    ...configs.map((at) => ({ json: NxWorkspace.fileset(at), excludeFields: ['compilerOptions.plugins'] })),
                    { dependentTasksOutputFiles: GENERATED_SOURCES },
                    { dependentTasksOutputFiles: '**/*.d.{ts,mts,cts}', transitive: true },
                    ...compilerInputs,
                    {
                        externalDependencies: ambient.flatMap((type) =>
                            Array.take(
                                [`@types/${type}`, ...Array.fromNullishOr(/^(?:@[^\/]+\/)?[^\/]+/v.exec(type)?.[0])].filter((name) => memberOf('.')?.names.has(name) === true),
                                1,
                            ),
                        ),
                    },
                ]),
            } satisfies TargetConfiguration;
            const lint = Option.flatMap(linter, (forProject) => forProject(root));
            const compiled = (folder: string, options: object, description: string) =>
                ({
                    executor: executor('build'),
                    options: { compiler: context.options.compiler, outDir: posix.join(folder, context.options.outDir), ...options },
                    ...target,
                    outputs: ['{options.outDir}'],
                    metadata: { description, help: Plugin.help(`${context.exec()} tsc --help`, '--explainFiles') },
                }) satisfies TargetConfiguration;
            const rows: readonly Plugin['TargetRow'][] = [
                ...(publishes(root)
                    ? ([
                          { verb: 'build', technology: 'typescript', target: compiled(root, {}, 'Checks the project and emits the JavaScript and declarations its tarball holds') },
                          { verb: 'pack', target: { dependsOn: ['...', targetName('build')] } },
                      ] satisfies readonly Plugin['TargetRow'][])
                    : [{ verb: 'check', merge: true, technology: 'typescript', target: compiled(posix.join(context.cacheRoot, 'tsc', '{projectName}'), { emitDeclarationOnly: true }, 'Checks the TypeScript files of the project under every runtime listing them') } satisfies Plugin['TargetRow']]),
                ...Option.toArray(lint).flatMap((data): readonly Plugin['TargetRow'][] => {
                    const linting = { executor: '@nx/oxlint:lint', weight: context.cores, dependsOn: target.dependsOn, inputs: Plugin.joinInputs([...target.inputs, ...configs.map((at) => NxWorkspace.fileset(at)), ...data.inputs]) };
                    return [
                        { verb: 'check', merge: true, technology: 'oxlint', target: { ...linting, options: data.options, cache: true, metadata: { description: 'Checks Oxlint rules', help: data.help } } },
                        {
                            verb: 'fix',
                            merge: root === '.' || Option.isSome(stylelintTargets(root).fix),
                            technology: 'oxlint',
                            target: { ...linting, options: { fix: true, ...data.options }, metadata: { description: root === '.' ? 'Applies oxlint fixes to files outside every other TypeScript project' : 'Applies oxlint fixes to files of the project folder', help: data.help } },
                        },
                    ];
                }),
            ];
            return { rows, sources: [...reads.sources, ...configs, ...Option.toArray(lint).flatMap(Struct.get('sources')), ...(context.options.oxlintConfig === undefined && Option.isSome(lint) ? [OXLINT_GLOB] : [])], installed: [...installedConfigs, ...Option.toArray(lint).flatMap(Struct.get('installed'))] };
        };

        const handleNode = {
            unregistered: (file: string, root: string) => Effect.succeed(context.unregistered(root, [escapeGlob(file)])),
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
                const declaring = workspaces.flatMap(({ root }) =>
                    sourcesOf.has(root) && memberOf(root)?.publishable === true && Record.keys({ ...manifests.get(root)?.dependencies, ...manifests.get(root)?.devDependencies }).some((name) => !Record.has(manifests.get(root)?.peerDependencies ?? {}, name)) ? [NxWorkspace.projectAt(root)] : [],
                );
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
                                            dependsOn: [...['codegen', 'typegen'].map((verb) => ({ projects: ['tag:npm:*', ...foreign], target: targetName(verb) })), ...(Array.isReadonlyArrayNonEmpty(declaring) ? [{ projects: declaring, target: targetName('build') }] : [])],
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
                const own = sourcesOf.has('.') ? typedRows('.') : { rows: [], sources: [], installed: [] };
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
                return {
                    projects: {
                        '.': {
                            metadata: { technologies: ['typescript', manager] },
                            targets: [
                                ...own.rows,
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
                        ...Array.fromNullishOr(context.options.jscpdConfig),
                        `*/**/${NxWorkspace.MANIFESTS[0]}`,
                        ...Array.fromNullishOr(context.options.knipConfig),
                        ...Option.toArray(stylelintConfig),
                        ...workspaces.map(({ root }) => escapeGlob(posix.join(root, 'project.json'))),
                        ...own.sources,
                        ...Array.fromNullishOr(context.options.oxlintConfig),
                    ]),
                    listings: [SCRIPTS],
                    installed: Array.dedupe([...Option.toArray(knip).flatMap(Struct.get('installed')), ...own.installed, ...Option.toArray(oxlintManifest), ...Option.toArray(stylelintData).flatMap(Struct.get('installed')), ...replacements.flatMap(Struct.get('installed'))]),
                };
            }),
            project: Effect.fnUntraced(function* (file: string, root: string) {
                const member = memberOf(root);
                const manifest = member?.manifest;
                const publishable = member?.publishable === true;
                const buildFiles = decodeExecutableFiles(manifest?.publishConfig?.['executableFiles'])
                    .pipe(Option.getOrElse(Array.empty<string>))
                    .map((at) => posix.join(root, at));
                const typedProject = sourcesOf.has(root) && member?.foreign !== true ? Option.some(typedRows(root)) : Option.none();
                const publint = publishable ? NxWorkspace.findManifest('publint', join(workspaceRoot, file)) : undefined;
                const harnessEntry = Option.fromUndefinedOr(context.options.benchHarness).pipe(
                    Option.filter((harness) => member?.names.has(harness.package) === true),
                    Option.map(Struct.get('entry')),
                );
                const harness = yield* harnessEntry.pipe(
                    Option.filter((entry) => existsSync(join(workspaceRoot, root, entry))),
                    Option.map((entry) => evaluateConfig('bench', posix.join(root, entry)).pipe(Effect.map((declared) => ({ entry, ...declared })))),
                    Effect.transposeOption,
                );
                const stylelint = stylelintTargets(root);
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
                const archive = posix.join(context.options.outputPath === undefined ? root : resolveOutput(context.options.outputPath, root), `${NxWorkspace.slug(manifest?.name ?? posix.basename(root))}.tgz`);
                const targets: readonly Plugin['TargetRow'][] = [
                    ...(publishable
                        ? [
                              {
                                  verb: 'pack',
                                  release: true,
                                  technology: 'npm',
                                  target: {
                                      executor: executor('pack'),
                                      options: { outputPath: archive },
                                      dependsOn: ['...', targetName('codegen')],
                                      cache: true,
                                      inputs: Plugin.joinInputs([
                                          NxWorkspace.fileset(root, '**/*'),
                                          ...packingFiles.map((at) => NxWorkspace.fileset(at)),
                                          ...(members.get(root)?.versioned ?? []).map((at) => ({ json: NxWorkspace.fileset(at, NxWorkspace.MANIFESTS[0]), fields: ['version'] })),
                                          posix.join('{workspaceRoot}', '[Ll][Ii][Cc][Ee][Nn][CScs][Ee]*'),
                                          { dependentTasksOutputFiles: '**/*' },
                                          { runtime: `${manager} --version` },
                                          { externalDependencies: [...packing.packages] },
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
                    ...Option.toArray(typedProject).flatMap(Struct.get('rows')),
                    ...(publint === undefined
                        ? []
                        : [
                              {
                                  verb: 'check',
                                  merge: true,
                                  technology: 'publint',
                                  target: {
                                      executor: context.nxExecutor('run'),
                                      options: { commands: [['publint', 'run', archive, '--strict']] },
                                      dependsOn: [targetName('pack')],
                                      cache: true,
                                      inputs: [{ dependentTasksOutputFiles: '**/*.tgz' }, { externalDependencies: ['publint'] }],
                                      metadata: { description: 'Checks the packed tarball against package.json with publint', help: help('publint run', '--level', 'warning') },
                                  } satisfies TargetConfiguration,
                              },
                          ]),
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
                const technologies = [...(sourcesOf.has(root) ? ['typescript'] : []), ...(publishable ? ['npm'] : []), ...worker.pipe(Option.as('cloudflare'), Option.toArray)];
                return {
                    ...((manifest !== undefined || Array.isReadonlyArrayNonEmpty(targets)) && {
                        projects: { [root]: { ...(publishable && { release: {} }), metadata: { ...(technologies.length > 0 && { technologies }), ...(member !== undefined && { platforms: member.platforms }), ...(buildFiles.length > 0 && { buildFiles }) }, targets } },
                    }),
                    edges: member?.edges ?? [],
                    sources: Array.dedupe([
                        escapeGlob(file),
                        ...(publishable ? packingFiles.map(escapeGlob) : []),
                        ...(member?.sources ?? []),
                        ...Option.toArray(typedProject).flatMap(Struct.get('sources')),
                        escapeGlob(cloudflare),
                        ...stylelint.sources,
                        ...Option.toArray(worker).flatMap(({ sources }) => sources.map(escapeGlob)),
                        ...Option.toArray(harness).flatMap(({ loaded }) => loaded.map(escapeGlob)),
                    ]),
                    listings: [...[TYPED_SOURCES, MANIFESTS].map((files) => posix.join(escapeGlob(root), files)), ...overrideGlobs, ...Option.toArray(harnessEntry).map((entry) => escapeGlob(posix.join(root, entry))), ...(publishable ? PNPM_HOOKS : [])],
                    installed: Array.dedupe([...Option.toArray(typedProject).flatMap(Struct.get('installed')), ...Option.toArray(worker).flatMap(Struct.get('installed')), ...stylelint.installed, ...Array.fromNullishOr(publint)]),
                };
            }),
        };
        return (file: string) => {
            const root = posix.dirname(file);
            const member = memberOf(root);
            return Match.value({ registered: owners.has(root), name: posix.basename(file), root, manifested: member !== undefined }).pipe(
                Match.when({ registered: false }, () => handleNode.unregistered),
                Match.when({ name: 'project.json', manifested: true }, () => handleNode.manifestedProject),
                Match.when({ root: '.', name: NxWorkspace.MANIFESTS[0] }, () => handleNode.rootManifest),
                Match.orElse(() => handleNode.project),
            )(file, root);
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
