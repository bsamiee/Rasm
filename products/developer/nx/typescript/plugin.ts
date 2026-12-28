import { existsSync } from 'node:fs';
import { dirname, join, posix, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { DependencyType, detectPackageManager, escapeGlob, hashArray, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getCatalogManager, getLockFileName, type PackageJson } from '@nx/devkit/internal';
import { CodegenModule } from '@rasm/nx/codegen-module';
import { evaluate } from '@rasm/nx/evaluate';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Function, Match, Number, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { matchGlobPaths } from 'nx/src/native';
import { openSolution } from '#/open-solution';
import { resolveConfig } from '#/resolve-config';
import { SupportedVersions } from '#/supported-versions';

// --- [VALUES] --------------------------------------------------------------------------

const CONFIG_DIR = /^\$\{configdir\}/iv;
const DECLARATIONS = '**/*.d.{ts,mts,cts,*.ts}';
const FILE_LISTS = ['files', 'include', 'exclude'] as const;
const GENERATED_SOURCES = '**/*.{ts,tsx,mts,cts,json}';
const LICENSES = '[Ll][Ii][Cc][Ee][Nn][CScs][Ee]*';
const MANIFESTS = `**/{${NxWorkspace.MANIFESTS[0]},project.json}`;
const OXLINT_GLOB = '**/{.oxlintrc.json,.oxlintrc.jsonc,oxlint.config.ts,oxlint.config.mts}';
const SCRIPTS = '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}';
const SOLUTION = 'tsconfig.json';
const STYLESHEETS = '**/*.css';
const TYPESCRIPT_SOURCES = '**/*.{ts,tsx,mts,cts}';
const WILDCARD = /[*?]/v;
const WORKSPACE_ALIAS = /^workspace:(?<name>(?:@[^\/]+\/)?[^\/@]+)@/v;
const WORKSPACE_SOURCES = '**/*.{ts,mts,cts,js,mjs,cjs,json}';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    ...Struct.Record(['outputPath', 'oxlintConfig', 'stylelintConfig', 'knipConfig', 'jscpdConfig'], Schema.optionalKey(Schema.NonEmptyString)),
    compiler: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('typescript'))),
    outDir: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('dist'))),
    supported: Schema.optionalKey(SupportedVersions.Source),
    aligned: Schema.optionalKey(Schema.Record(Schema.String, Schema.String.pipe(Schema.Array))),
    benchHarness: Schema.optionalKey(Schema.Struct({ package: Schema.NonEmptyString, entry: Schema.NonEmptyString })),
});
const KnipPlugins = Schema.Struct({
    Plugins: Schema.Record(
        Schema.String,
        Schema.Struct({
            config: Schema.optionalKey(Schema.Unknown),
            isRootOnly: Schema.optionalKey(Schema.Boolean),
            isEnabled: Schema.declare((value: unknown): value is (input: Record.ReadonlyRecord<string, unknown>) => unknown => Predicate.isFunction(value)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(Function.constFalse))),
        }),
    ),
});
const JscpdJson = Schema.fromJsonString(Schema.Struct({ pattern: Schema.String.pipe(Schema.NullOr, Schema.optionalKey), ignore: Schema.Array(Schema.String).pipe(Schema.optionalKey) }));
const SolutionAnswer = Schema.Struct({ configs: Schema.Array(Schema.Struct({ path: Schema.String, ...Struct.Record(['files', 'types', 'references'], Schema.Array(Schema.String)) })), ...Struct.Record(['sources', 'installed'], Schema.Array(Schema.String)), allowJs: Schema.Boolean });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeKnipPlugins = Schema.decodeUnknownEffect(KnipPlugins);
const decodePaths = Schema.decodeUnknownOption(Schema.Array(Schema.String));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: MANIFESTS,
    dependencies: true,
    versionActions: '@nx/js/src/release/version-actions',
    options: Options,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, isProject, relativize, glob, executor, targetName, resolveOutput } = context;
        const evaluateConfig = <K extends keyof typeof resolveConfig.replies>(kind: K, file: string) => evaluate({ module: import.meta.resolve('#/resolve-config'), reply: resolveConfig.replies[kind], source: { workspaceRoot, file }, task: { kind } });
        const manager = detectPackageManager(workspaceRoot);
        const managerCommands = context.commands();
        const publishBin = managerCommands.publishArgv('{args.file}', undefined, 'registry', '{args.distTag}').command;
        const help = (words: string, ...args: readonly string[]) => Plugin.help(`${managerCommands.exec} ${words} --help`, ...args);
        const base = join(workspaceRoot, NxWorkspace.MANIFESTS[0]);
        const owners = new Map(
            new Set(context.configFiles.values().map(posix.dirname))
                .values()
                .filter((root) => (root === '.' ? context.configFiles.includes(NxWorkspace.MANIFESTS[0]) : isProject(root)))
                .map((root) => [root, root] as const),
        );
        const owner = (file: string) => findProjectForPath(file, owners) ?? '.';
        const present = (config: string) => existsSync(join(workspaceRoot, config));
        const rootMissed = missed.includes(NxWorkspace.MANIFESTS[0]);
        const hasSolution = present(SOLUTION);
        const sourcesOf = Map.groupBy(hasSolution ? (yield* glob([TYPESCRIPT_SOURCES])).flat() : [], owner);
        const compiles = missed.some((file) => sourcesOf.has(posix.dirname(file)));
        const catalogs = getCatalogManager(workspaceRoot);
        const manifests = new Map(
            context.configFiles
                .values()
                .filter((file) => posix.basename(file) === NxWorkspace.MANIFESTS[0] && owners.has(posix.dirname(file)))
                .map((file) => [posix.dirname(file), readJsonFile<Partial<PackageJson> & { readonly browser?: unknown; readonly os?: readonly string[] }>(join(workspaceRoot, file))] as const),
        );
        const byName = new Map(manifests.entries().flatMap(([root, manifest]) => (manifest.name === undefined ? [] : [[manifest.name, root] as const])));
        const members = new Map(
            manifests.entries().map(([root, manifest]) => {
                const names = new Set(Struct.keys(NxWorkspace.dependencyFields).flatMap((section) => Record.keys(manifest[section] ?? {})));
                const linksOf = (section: Record.ReadonlyRecord<string, string> = {}) =>
                    Record.toEntries(section).flatMap(([key, value]) => {
                        const name = WORKSPACE_ALIAS.exec(catalogs?.resolveCatalogReference(workspaceRoot, key, value) ?? value)?.groups?.['name'] ?? key;
                        return Array.fromNullishOr(byName.get(name)).map((target) => ({ key, target, aliased: key !== name }));
                    });
                const links = [manifest.dependencies, manifest.devDependencies, manifest.optionalDependencies].flatMap(linksOf);
                return [
                    root,
                    {
                        manifest,
                        names,
                        links,
                        unlinked: [manifest.dependencies, manifest.devDependencies, manifest.optionalDependencies].some((section = {}) => Record.toEntries(section).some(([key, value]) => value.startsWith('workspace:') && !links.some((link) => link.key === key))),
                        platforms: NxWorkspace.platforms(manifest.os ?? []),
                        publishable: manifest.version !== undefined && manifest.private !== true,
                        edges: Array.dedupe(links.filter(Struct.get('aliased')).map(Struct.get('target'))).map((target) => ({ source: root, target, type: DependencyType.implicit }) as const),
                        versioned: Array.dedupe([...links, ...linksOf(manifest.peerDependencies)].map(Struct.get('target'))),
                    },
                ] as const;
            }),
        );
        const codegen = targetName('codegen');
        const generators = new Map<string, boolean>();
        const generates = (projectRoot: string) => generators.getOrInsertComputed(projectRoot, (root) => Option.isSome(context.codegenModuleAt(root)) || codegen in context.readDeclaredTargets(root));
        const isPlatformLimited = (root: string) => manifests.get(root)?.os !== undefined;
        const catalogFiles = catalogs?.getCatalogDefinitionFilePaths() ?? [];
        const configureLinter = Effect.fnUntraced(function* (kind: 'oxlint' | 'stylelint', config: string) {
            const reply = yield* evaluateConfig(kind, config);
            const graph = Plugin.imports({ workspaceRoot, file: config, files: reply.loaded, specifiers: [kind, ...reply.specifiers] });
            const roots = graph.workspace.map(Struct.get('root'));
            const packages = roots.map((root) => posix.join(escapeGlob(root), WORKSPACE_SOURCES));
            const coverage = packages.length === 0 ? [] : matchGlobPaths(packages, [...reply.loaded]);
            return {
                ...Struct.omit(reply, ['loaded', 'specifiers']),
                ...graph,
                config,
                folder: posix.dirname(config),
                roots,
                inputs: [...reply.loaded.filter((_, index) => coverage[index] !== true).map((file) => NxWorkspace.fileset(file)), ...packages.map((files) => posix.join('{workspaceRoot}', files)), { externalDependencies: [...graph.packages] }],
                sources: reply.loaded.map(escapeGlob),
            };
        });
        const oxlintManifest = compiles || rootMissed ? Option.fromUndefinedOr(NxWorkspace.findManifest('oxlint', base)) : Option.none();
        const stylelintConfig = Array.fromNullishOr(context.options.stylelintConfig).filter(present);
        const [lintConfigFiles, scriptListings, stylesheets] = yield* Effect.all(
            [
                Option.isNone(oxlintManifest) ? Effect.succeed([]) : UndefinedOr.match(context.options.oxlintConfig, { onUndefined: () => Effect.map(glob([OXLINT_GLOB]), Array.flatten), onDefined: (config) => Effect.succeed([config].filter(present)) }),
                rootMissed && Option.isSome(oxlintManifest)
                    ? glob(
                          [SCRIPTS],
                          Array.difference([...sourcesOf.keys()], ['.']).map((root) => posix.join(escapeGlob(root), '**')),
                      )
                    : Effect.succeed([]),
                stylelintConfig.length > 0 && NxWorkspace.findManifest('stylelint', base) !== undefined ? glob([STYLESHEETS]) : Effect.succeed([]),
            ],
            { concurrency: 'unbounded' },
        );
        const cssRoots = new Set(Array.difference(stylesheets.flat().map(owner), ['.']));
        const [stylelint] = yield* Effect.forEach(missed.some((file) => cssRoots.has(posix.dirname(file))) ? stylelintConfig : [], (config) => configureLinter('stylelint', config));
        const unownedScripts = scriptListings.flat();
        const governing = yield* Effect.forEach(lintConfigFiles, (config) => configureLinter('oxlint', config));
        const checksRootScripts = hasSolution && unownedScripts.length > 0 && governing.find(({ folder }) => context.options.oxlintConfig !== undefined || folder === '.')?.typeAware === true;
        const solution =
            compiles || checksRootScripts
                ? yield* context
                      .answers({
                          name: `${context.pluginName}-solution`,
                          key: context.options.compiler,
                          schema: SolutionAnswer,
                          files: [SOLUTION],
                          tracks: ({ sources, installed, allowJs }) => ({ sources, installed: [...installed, ...Array.fromNullishOr(NxWorkspace.findManifest(context.options.compiler, base))], listings: [allowJs ? SCRIPTS : TYPESCRIPT_SOURCES] }),
                          answer: () =>
                              openSolution(workspaceRoot, context.options.compiler, SOLUTION).pipe(
                                  Effect.map(({ parsedConfigs }) => {
                                      const paths = new Set(parsedConfigs.flatMap(({ path }) => Plugin.extendedConfigs(path).paths));
                                      const [workspaceConfigs, installedConfigs] = Array.partition(paths, (file) => Result.liftPredicate(relativize(file), NxWorkspace.isWorkspacePath, () => file));
                                      return {
                                          configs: parsedConfigs.map(({ path, files, options, references }) => ({ path, files: [...files], types: options.types ?? [], references })),
                                          sources: Array.dedupe([SOLUTION, ...workspaceConfigs]).map(escapeGlob),
                                          installed: installedConfigs,
                                          allowJs: parsedConfigs.some(({ options }) => (options.allowJs ?? options.checkJs) === true),
                                      };
                                  }),
                                  Effect.scoped,
                                  Effect.result,
                                  Effect.map((result) => ({ [SOLUTION]: result })),
                              ),
                      })
                      .pipe(
                          Effect.flatMap((answers) => Effect.fromNullishOr(answers.get(SOLUTION))),
                          Effect.flatMap(Effect.fromResult),
                      )
                : { configs: [], installed: [], sources: [], allowJs: false };
        const programRoots = new Map(owners.entries().filter(([root]) => sourcesOf.has(root)));
        const programOwner = (file: string) => findProjectForPath(file, programRoots) ?? '.';
        const runtimes = solution.configs.map(({ files, types, path, references }) => {
            const { read } = Plugin.extendedConfigs(path);
            return {
                path,
                references,
                read: read.keys().toArray(),
                projects: new Set(files.values().map((file) => programOwner(relativize(file)))),
                types,
                lists: [...read].flatMap(([config, raw]) =>
                    FILE_LISTS.flatMap((field) => {
                        const entries = Predicate.hasProperty(raw, field) ? Option.getOrElse(decodePaths(raw[field]), Array.empty<string>) : [];
                        return entries.map((entry) => {
                            const pattern = relativize(
                                resolve(
                                    dirname(config),
                                    entry.replace(CONFIG_DIR, () => dirname(path)),
                                ),
                            );
                            const folder = posix.join('.', ...Array.takeWhile(pattern.split('/'), (part) => !WILDCARD.test(part)));
                            return { folder, project: programOwner(folder), entry: [relativize(path), field, pattern] };
                        });
                    }),
                ),
            };
        });

        const descendants = Map.groupBy(
            owners.keys().flatMap((child) => NxWorkspace.ancestors(child).map((parent) => ({ child, parent }))),
            Struct.get('parent'),
        );
        const backends = ['tsrs', 'oxlint-tsgolint'].filter((name) => NxWorkspace.findManifest(name, base) !== undefined);
        const builds = new Set(sourcesOf.entries().flatMap(([root, files]) => (root !== '.' && members.get(root)?.publishable === true && files.some((file) => file !== posix.join(root, CodegenModule.file)) ? [root] : [])));
        const byPath = new Map(runtimes.map((runtime) => [runtime.path, runtime]));
        const programOf = (root: string) => `program:${root}`;
        const compile = (root: string) => {
            const readsSolution = sourcesOf.has(root) || checksRootScripts;
            const active = readsSolution ? runtimes.filter(({ projects }) => projects.has(root)) : [];
            const consumedRuntimes = Traversal.from(active, ({ references }) => references.flatMap((file) => Array.fromNullishOr(byPath.get(file))));
            const reads = Array.dedupe([...(readsSolution ? [SOLUTION] : []), ...consumedRuntimes.flatMap(Struct.get('read')).map(relativize)]).filter(NxWorkspace.isWorkspacePath);
            const configInputs = (...unread: readonly string[]) => [...reads.map((configFile) => ({ json: NxWorkspace.fileset(configFile), excludeFields: [...FILE_LISTS, ...unread] })), { externalDependencies: [programOf(root)] }];
            const ambient = Array.dedupe(consumedRuntimes.flatMap(Struct.get('types')));
            const dependencyRoots = Array.difference(Array.dedupe((members.get(root)?.links ?? []).map(Struct.get('target'))), [root]);
            const upstream = Record.collect(
                Array.groupBy(
                    dependencyRoots.flatMap((dependencyRoot) => [
                        ...(!isPlatformLimited(dependencyRoot) && generates(dependencyRoot) ? [{ dependencyRoot, target: codegen }] : []),
                        ...(sourcesOf.has(dependencyRoot) ? [{ dependencyRoot, target: builds.has(dependencyRoot) ? targetName('build') : targetName('check', 'typescript') }] : []),
                    ]),
                    Struct.get('target'),
                ),
                (target, producers) => ({ projects: producers.map(({ dependencyRoot }) => NxWorkspace.projectSelector(dependencyRoot)), target }),
            );
            const commonInputs = [
                ...[SCRIPTS, '**/*.json'].map((files) => posix.join('{projectRoot}', files)),
                `^${posix.join('{projectRoot}', DECLARATIONS)}`,
                `^${'manifest' in (context.nxJsonConfiguration.namedInputs ?? {}) ? 'manifest' : posix.join('{projectRoot}', NxWorkspace.MANIFESTS[0])}`,
                { dependentTasksOutputFiles: GENERATED_SOURCES },
                { dependentTasksOutputFiles: DECLARATIONS, transitive: true },
                {
                    externalDependencies: ambient.flatMap((type) =>
                        Array.take(
                            [`@types/${type}`, ...Array.fromNullishOr(/^(?:@[^\/]+\/)?[^\/]+/v.exec(type)?.[0])].filter((name) => members.get('.')?.names.has(name) === true),
                            1,
                        ),
                    ),
                },
            ];
            const target = { weight: 1, dependsOn: ['...', ...(isPlatformLimited(root) ? [] : [codegen]), ...upstream], cache: true, inputs: Plugin.joinInputs([...commonInputs, ...configInputs('compilerOptions.plugins'), { externalDependencies: [context.options.compiler] }]) } satisfies TargetConfiguration;
            const lintFiles = root === '.' ? unownedScripts.map((file) => NxWorkspace.fileset(file)) : [posix.join('{projectRoot}', SCRIPTS)];
            const lint = (Option.isSome(oxlintManifest) && (root !== '.' || unownedScripts.length > 0) ? [context.options.oxlintConfig] : []).map((explicit) => {
                const above = NxWorkspace.ancestorsOrSelf(root);
                const lintConfigs = explicit === undefined ? governing.filter(({ config, folder }) => above.includes(folder) || NxWorkspace.ancestors(config).includes(root)) : governing;
                const [closest] = explicit === undefined ? above.flatMap((ancestor) => lintConfigs.filter(({ folder }) => folder === ancestor)) : lintConfigs;
                const typeAware = closest?.typeAware === true;
                const nestedProjectRoots = root === '.' ? [] : (descendants.get(root) ?? []).flatMap(({ child }) => (sourcesOf.has(child) ? [child] : []));
                return {
                    typeAware,
                    typeCheck: typeAware && closest.typeCheck !== false,
                    options: {
                        ...(explicit !== undefined && { config: explicit }),
                        ...(closest?.denyWarnings === true && { denyWarnings: true }),
                        ...(closest?.maxWarnings !== undefined && { maxWarnings: closest.maxWarnings }),
                        ...(nestedProjectRoots.length > 0 && { nestedProjectRoots }),
                        ...(root === '.' && { lintFilePatterns: unownedScripts }),
                    },
                    inputs: [...lintFiles, ...lintConfigs.flatMap(Struct.get('inputs')), { externalDependencies: ['oxlint', ...(typeAware ? backends : [])] }],
                    sources: [...lintConfigs.flatMap(Struct.get('sources')), explicit === undefined ? OXLINT_GLOB : escapeGlob(explicit)],
                    folders: lintConfigs.flatMap(Struct.get('roots')),
                    installed: [...Option.toArray(oxlintManifest), ...lintConfigs.flatMap(Struct.get('installed'))],
                };
            });
            const executorSync = members.get(root)?.manifest.executors === undefined ? {} : { syncGenerators: [context.nxExecutor('executor-schemas')] };
            const compileTarget = (folder: string, options: object, description: string) =>
                ({ executor: executor('build'), options: { compiler: context.options.compiler, outDir: posix.join(folder, context.options.outDir), ...options }, ...target, ...executorSync, outputs: ['{options.outDir}'], metadata: { description } }) satisfies TargetConfiguration;
            const compiler: Plugin['TargetRow'] = builds.has(root)
                ? { verb: 'build', technology: 'typescript', target: compileTarget(root, {}, 'Checks the project and emits the JavaScript and declarations its tarball holds') }
                : { verb: 'check', merge: true, technology: 'typescript', target: compileTarget(posix.join(context.cacheRoot, 'tsc', '{projectName}'), { emitDeclarationOnly: true }, 'Checks the TypeScript files of the project under every runtime listing them') };
            const rows: readonly Plugin['TargetRow'][] = [
                ...(sourcesOf.has(root) ? [compiler] : []),
                ...lint.flatMap((data): readonly Plugin['TargetRow'][] => {
                    const generated = target.dependsOn.filter((entry) => Predicate.isString(entry) || entry.target === codegen);
                    const commonTarget = {
                        executor: '@nx/oxlint:lint',
                        dependsOn: data.typeAware ? target.dependsOn : generated,
                        inputs: Plugin.joinInputs([...(data.typeAware ? [...commonInputs, ...configInputs()] : [NxWorkspace.fileset(root, NxWorkspace.MANIFESTS[0]), { dependentTasksOutputFiles: GENERATED_SOURCES }]), ...data.inputs]),
                    };
                    const command = help('oxlint', ...(data.typeCheck ? ['--type-check'] : []));
                    return [
                        { verb: 'typegen', target: { executor: 'nx:noop', dependsOn: generated, inputs: lintFiles, metadata: { description: 'Generates the sources Oxlint reads without compiling the project' } } },
                        {
                            verb: 'check',
                            merge: true,
                            technology: 'oxlint',
                            target: {
                                ...commonTarget,
                                ...(data.typeAware && { weight: Number.min(4, context.cores) }),
                                options: { ...data.options, ...(data.typeCheck && { typeCheck: true }) },
                                cache: true,
                                metadata: { description: data.typeCheck ? 'Checks Oxlint rules and TypeScript diagnostics in the editor program' : 'Checks Oxlint rules on project files', help: command },
                            },
                        },
                        {
                            verb: 'fix',
                            merge: root === '.' || cssRoots.has(root),
                            technology: 'oxlint',
                            target: { ...commonTarget, options: { fix: true, ...data.options }, metadata: { description: root === '.' ? 'Applies oxlint fixes to files outside every other TypeScript project' : 'Applies oxlint fixes to files of the project folder', help: command } },
                        },
                    ];
                }),
            ];
            const above = NxWorkspace.ancestors(root);
            const lists = active.flatMap(Struct.get('lists')).flatMap(({ folder, project, entry }) => (project === root || above.includes(folder) ? entry : []));
            return {
                rows,
                externalNodes: { [programOf(root)]: { name: programOf(root), type: 'program', data: { packageName: root, version: hashArray(lists) } } },
                edges: dependencyRoots.flatMap((dependencyRoot) => (sourcesOf.has(dependencyRoot) ? [{ source: programOf(root), target: programOf(dependencyRoot), type: DependencyType.static } as const] : [])),
                folders: [...dependencyRoots, ...lint.flatMap(Struct.get('folders'))],
                sources: [...(readsSolution ? solution.sources : []), ...lint.flatMap(Struct.get('sources'))],
                installed: [...(readsSolution ? solution.installed : []), ...lint.flatMap(Struct.get('installed'))],
            };
        };

        const typescriptPart = (root: string) => (sourcesOf.has(root) || (root === '.' && unownedScripts.length > 0) ? compile(root) : { rows: [], externalNodes: {}, edges: [], folders: [], sources: [], installed: [] });
        const handleNode = {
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
                                        options: { commands: [['jscpd', '--config', config, '.']] },
                                        cache: true,
                                        inputs: [posix.join('{workspaceRoot}', pattern ?? '**/*'), ...ignore.map((ignoredGlob) => posix.join('!{workspaceRoot}', ignoredGlob)), NxWorkspace.fileset(config), { runtime: 'jscpd --version' }],
                                        metadata: { description: 'Checks duplicated code jscpd selects', help: Plugin.help('jscpd --help', '--min-lines', '5') },
                                    },
                                })),
                            ),
                        ),
                });
                const workspaces = manifests
                    .entries()
                    .flatMap(([root, { name }]) => (root === '.' || name === undefined ? [] : [root]))
                    .toArray();
                const generating = workspaces.filter((root) => !isPlatformLimited(root) && generates(root)).map(NxWorkspace.projectSelector);
                const declaring = workspaces.flatMap((root) =>
                    sourcesOf.has(root) && members.get(root)?.publishable === true && Record.keys({ ...manifests.get(root)?.dependencies, ...manifests.get(root)?.devDependencies }).some((name) => !Record.has(manifests.get(root)?.peerDependencies ?? {}, name)) ? [NxWorkspace.projectSelector(root)] : [],
                );
                const knipManifest = NxWorkspace.findManifest('knip', base);
                const knip = yield* Effect.forEach(Array.fromNullishOr(knipManifest), (manifest) =>
                    Effect.tryPromise({ try: (): Promise<unknown> => import(new URL('dist/plugins.js', pathToFileURL(manifest)).href), catch: (cause) => new Cause.UnknownError(cause, `${manifest} holds no knip plugin map at dist/plugins.js`) }).pipe(
                        Effect.flatMap(decodeKnipPlugins),
                        Effect.flatMap(({ Plugins }) => {
                            const input = { cwd: workspaceRoot, rootCwd: workspaceRoot, manifest: manifests.get('.'), dependencies: new Set(members.values().flatMap(Struct.get('names'))), config: {}, getScriptCommands: Array.empty };
                            return Effect.filter(Record.values(Plugins), ({ isEnabled }) => Effect.tryPromise({ try: () => Promise.resolve(isEnabled(input)), catch: Function.constFalse }).pipe(Effect.map(Boolean), Effect.orElseSucceed(Function.constFalse)), { concurrency: 'unbounded' });
                        }),
                        Effect.map((enabledPlugins): Plugin['TargetRow'] => ({
                            verb: 'check',
                            merge: true,
                            technology: 'knip',
                            target: {
                                executor: context.nxExecutor('run'),
                                options: { env: { JITI_TRY_NATIVE: 'true' }, commands: [['knip', ...Array.fromNullishOr(context.options.knipConfig).flatMap((configFile) => ['--config', configFile])]] },
                                dependsOn: [...(generating.length > 0 ? [{ projects: generating, target: codegen }] : []), ...(declaring.length > 0 ? [{ projects: declaring, target: targetName('build') }] : [])],
                                cache: true,
                                inputs: [
                                    '{workspaceRoot}/**/*.{js,mjs,cjs,jsx,ts,tsx,mts,cts,json,jsonc,json5}',
                                    ...Array.dedupe(enabledPlugins.flatMap(({ config, isRootOnly }) => Option.getOrElse(decodePaths(config), Array.empty<string>).map((pattern) => posix.join(isRootOnly === true ? '{workspaceRoot}' : '{workspaceRoot}/**', pattern)))),
                                    ...(matchGlobPaths([SCRIPTS], [...Array.fromNullishOr(context.options.knipConfig)])[0] === true ? [posix.join('{workspaceRoot}', STYLESHEETS)] : []),
                                    ...Array.dedupe([...Array.fromNullishOr(context.options.knipConfig), ...catalogFiles, getLockFileName(manager)]).map((file) => NxWorkspace.fileset(file)),
                                    { dependentTasksOutputFiles: GENERATED_SOURCES },
                                    { externalDependencies: ['knip'] },
                                ],
                                metadata: { description: 'Checks workspace knip analysis', help: help('knip', '--production') },
                            },
                        })),
                    ),
                );
                const own = typescriptPart('.');
                const replacements = yield* Effect.forEach(Array.fromNullishOr(context.options.supported), (source) =>
                    Effect.map(SupportedVersions.patched(source, [...(members.get('.')?.names ?? [])], base), ({ version, files }) =>
                        Record.collect(Array.groupBy(files, Struct.get('dependency')), (tool, entries) => {
                            const packageName = posix.join(source.package, 'replacements', tool);
                            const name = `npm:${packageName}` as const;
                            const hash = hashArray(
                                Array.sort(
                                    Array.flatMapNullishOr(entries, ({ file, release, published }) => {
                                        const bytes = Plugin.installedFileHash(file);
                                        return published.some((publishedFile) => Plugin.installedFileHash(publishedFile) === bytes) ? hashArray([source.package, version, ...release]) : bytes;
                                    }),
                                    Order.String,
                                ),
                            );
                            return {
                                node: { type: 'npm', name, data: { packageName, version, hash } } as const,
                                edges: [
                                    { source: name, target: `npm:${source.package}` },
                                    { source: `npm:${tool}`, target: name },
                                ].map((edge) => ({ ...edge, type: DependencyType.static }) as const),
                                installed: entries.map(Struct.get('file')),
                            };
                        }),
                    ),
                ).pipe(Effect.map(Array.flatten));
                return {
                    projects: {
                        '.': {
                            metadata: { technologies: ['typescript', manager] },
                            targets: [
                                ...own.rows,
                                ...knip,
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
                                                    lockCommands: [...(manager === 'pnpm' ? [] : [[manager, 'install']]), [manager, 'dedupe']],
                                                },
                                            },
                                        ],
                                    },
                                    inputs: [],
                                    description: `Upgrades exact dependency pins and updates the ${manager} lockfile`,
                                }),
                            ],
                        },
                    },
                    externalNodes: { ...own.externalNodes, ...Record.fromIterableWith(replacements, ({ node }) => [node.name, node]) },
                    edges: [...own.edges, ...replacements.flatMap(Struct.get('edges'))],
                    sources: Array.dedupe([...catalogFiles, ...Array.fromNullishOr(context.options.jscpdConfig), `*/**/${NxWorkspace.MANIFESTS[0]}`, ...Array.fromNullishOr(context.options.knipConfig), ...workspaces.map((root) => escapeGlob(posix.join(root, 'project.json'))), ...own.sources]),
                    folders: own.folders,
                    listings: [SCRIPTS, MANIFESTS, SOLUTION],
                    installed: Array.dedupe([...Array.fromNullishOr(knipManifest), ...own.installed, ...replacements.flatMap(Struct.get('installed'))]),
                };
            }),
            project: Effect.fnUntraced(function* (root: string) {
                const member = members.get(root);
                const manifest = member?.manifest;
                const publishable = member?.publishable === true;
                const buildFiles = decodePaths(manifest?.publishConfig?.['executableFiles'])
                    .pipe(Option.getOrElse(Array.empty<string>))
                    .map((file) => posix.join(root, file));
                const own = typescriptPart(root);
                const publint = publishable ? NxWorkspace.findManifest('publint', join(workspaceRoot, root, NxWorkspace.MANIFESTS[0])) : undefined;
                const harnessEntry = Option.fromUndefinedOr(context.options.benchHarness).pipe(
                    Option.filter((harness) => member?.names.has(harness.package) === true),
                    Option.map(Struct.get('entry')),
                );
                const harness = yield* harnessEntry.pipe(
                    Option.filter((entry) => existsSync(join(workspaceRoot, root, entry))),
                    Option.map((entry) => evaluateConfig('bench', posix.join(root, entry)).pipe(Effect.map((harnessModes) => ({ entry, ...harnessModes })))),
                    Effect.transposeOption,
                );
                const stylelintParts = Array.fromNullishOr(cssRoots.has(root) ? stylelint : undefined).map(({ config, roots, inputs, sources, dynamic, installed }) => {
                    const themeConfig = posix.join(root, 'theme.config.ts');
                    const themes: readonly Pick<ReturnType<typeof Plugin.imports>, 'workspace' | 'packages' | 'installed'>[] = present(themeConfig) ? [Plugin.imports({ workspaceRoot, file: themeConfig })] : dynamic.filter(({ name }) => manifest?.name === name || member?.names.has(name) === true);
                    const themeRoots = Array.dedupe(themes.flatMap(({ workspace }) => workspace.map(Struct.get('root'))));
                    const generating = roots.filter(generates).map(NxWorkspace.projectSelector);
                    const command = Array.make('stylelint', '--config', posix.relative(root, config), ...(descendants.get(root) ?? []).flatMap(({ child }) => ['--ignore-pattern', posix.join(posix.relative(root, child), '**')]));
                    const row = (verb: string, flags: readonly string[], rest: Pick<TargetConfiguration, 'cache'>, description: string): Plugin['TargetRow'] => ({
                        verb,
                        merge: true,
                        technology: 'stylelint',
                        target: {
                            executor: context.nxExecutor('run'),
                            options: { commands: [[...command, ...flags, STYLESHEETS]], cwd: root, env: { NODE_OPTIONS: '--throw-deprecation' } },
                            dependsOn: ['...', codegen, `^${codegen}`, ...(generating.length > 0 ? [{ projects: generating, target: codegen }] : [])],
                            ...rest,
                            inputs: Plugin.joinInputs([
                                posix.join('{projectRoot}', STYLESHEETS),
                                `^${posix.join('{projectRoot}', STYLESHEETS)}`,
                                NxWorkspace.fileset(themeConfig),
                                ...inputs,
                                ...themeRoots.map((themeRoot) => NxWorkspace.fileset(themeRoot, WORKSPACE_SOURCES)),
                                { externalDependencies: ['stylelint', ...themes.flatMap(Struct.get('packages'))] },
                            ]),
                            metadata: { description, help: help('stylelint', '--fix') },
                        },
                    });
                    return {
                        rows: [row('check', [], { cache: true }, 'Checks project stylesheets with Stylelint'), row('fix', ['--fix'], {}, 'Applies Stylelint fixes to project stylesheets')],
                        folders: [...roots, ...themeRoots],
                        sources: [escapeGlob(themeConfig), ...sources],
                        installed: [...installed, ...themes.flatMap(Struct.get('installed'))],
                    };
                });
                const cloudflare = posix.join(root, 'cloudflare.config.ts');
                const config = join(workspaceRoot, cloudflare);
                const hasWorkerConfig = existsSync(config);
                const generatedParts = yield* Effect.all([
                    ...Option.toArray(context.codegenModuleAt(root)).map((generator) => context.codegen({ root, ...generator })),
                    ...(hasWorkerConfig ? [context.codegen({ root, technology: 'cloudflare', module: `${context.pluginName}/worker-types`, options: { includeRuntime: NxWorkspace.findManifest('@cloudflare/workers-types', config) === undefined } })] : []),
                ]);
                const pinRows = Struct.keys(NxWorkspace.dependencyFields).flatMap((section) => Record.toEntries(manifest?.[section] ?? {}).flatMap(([name, specifier]) => Array.fromNullishOr(catalogs?.resolveCatalogReference(workspaceRoot, name, specifier)).map((version) => [name, specifier, version])));
                const catalog = publishable && Array.isArrayNonEmpty(pinRows) ? [{ name: `catalog:${root}`, type: 'catalog', data: { packageName: manifest?.name ?? root, version: hashArray(pinRows.flat()) } }] : [];
                const declaredFiles = manifest?.files;
                const lifecycle = ['prepack', 'prepare', 'postpack'].some((script) => manifest?.scripts?.[script] !== undefined);
                const packageFiles =
                    declaredFiles === undefined || lifecycle || declaredFiles.some((pattern) => pattern.startsWith('!'))
                        ? undefined
                        : Array.dedupe(
                              [
                                  ...declaredFiles.flatMap((pattern) => [pattern, posix.join(pattern, '**/*')]),
                                  NxWorkspace.MANIFESTS[0],
                                  '.npmignore',
                                  '.gitignore',
                                  '**/.npmignore',
                                  '**/.gitignore',
                                  '[Rr][Ee][Aa][Dd][Mm][Ee]*',
                                  LICENSES,
                                  '[Cc][Oo][Pp][Yy][Ii][Nn][Gg]*',
                                  '[Nn][Oo][Tt][Ii][Cc][Ee]*',
                                  ...Array.fromNullishOr(manifest?.main),
                                  ...(Predicate.isString(manifest?.browser) ? [manifest.browser] : []),
                                  ...(Predicate.isString(manifest?.bin) ? [manifest.bin] : Record.values(manifest?.bin ?? {})),
                              ].map((pattern) => posix.join('.', pattern)),
                          );
                const archive = posix.join(context.options.outputPath === undefined ? root : resolveOutput(context.options.outputPath, root), `${NxWorkspace.slug(manifest?.name ?? posix.basename(root))}.tgz`);
                const targets: readonly Plugin['TargetRow'][] = [
                    ...(publishable
                        ? [
                              {
                                  verb: 'pack',
                                  release: true,
                                  platforms: member.platforms,
                                  technology: 'npm',
                                  target: {
                                      executor: executor('pack'),
                                      ...(manifest?.executors !== undefined && { syncGenerators: [context.nxExecutor('executor-schemas')] }),
                                      options: { outputPath: archive, outDir: context.options.outDir, ...(packageFiles !== undefined && { files: packageFiles }) },
                                      dependsOn: ['...', ...(builds.has(root) ? [targetName('build')] : []), codegen],
                                      cache: true,
                                      inputs: Plugin.joinInputs([
                                          ...(packageFiles ?? ['**/*']).map((pattern) => NxWorkspace.fileset(root, pattern)),
                                          { json: NxWorkspace.fileset(NxWorkspace.MANIFESTS[0]), fields: ['license', 'repository'] },
                                          ...(members.get(root)?.versioned ?? []).map((dependencyRoot) => ({ json: NxWorkspace.fileset(dependencyRoot, NxWorkspace.MANIFESTS[0]), fields: ['version'] })),
                                          posix.join('{workspaceRoot}', LICENSES),
                                          { dependentTasksOutputFiles: '**/*' },
                                          { runtime: `${manager} --version` },
                                          { externalDependencies: catalog.map(Struct.get('name')) },
                                      ]),
                                      outputs: [NxWorkspace.fileset(archive)],
                                      metadata: { description: 'Packs the package tarball', help: Plugin.help(`${manager} pack --help`, '--json') },
                                  } satisfies TargetConfiguration,
                              },
                              context.publish({
                                  technology: manager,
                                  dependsOn: [targetName('pack')],
                                  files: ['**/*.tgz'],
                                  options: { commands: [[publishBin, 'publish', '--tag', '{args.distTag}', '{args.file}']], preview: [[publishBin, 'publish', '--dry-run', '--tag', '{args.distTag}', '{args.file}']] },
                                  description: 'Publishes the packed tarball to the registry under the dist-tag of the release version',
                                  help: `${publishBin} publish --help`,
                              }),
                          ]
                        : []),
                    ...own.rows,
                    ...(builds.has(root) ? [{ verb: 'check', target: { dependsOn: ['...', targetName('build')] } }] : []),
                    ...(publint === undefined
                        ? []
                        : [
                              {
                                  verb: 'check',
                                  platforms: member?.platforms ?? [],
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
                    ...stylelintParts.flatMap(Struct.get('rows')),
                    ...generatedParts.map(Struct.get('row')),
                    ...Option.toArray(harness).map(({ entry, modes }) =>
                        Plugin.bench(context, { description: `Measures the suites of benchmark harness ${entry} against the merge base`, help: `node ${entry} --help`, options: { entry, cwd: root }, configurations: Record.fromIterableWith(modes, (mode) => [mode, { mode }]) }),
                    ),
                ];
                const folders = [root, ...own.folders, ...stylelintParts.flatMap(Struct.get('folders'))];
                const listings = folders.map((folder) => posix.join(escapeGlob(folder), `**/{package.json,project.json,*.ts,*.tsx,*.mts,*.cts,*.css${folder === root && sourcesOf.has(root) && solution.allowJs ? ',*.js,*.mjs,*.cjs,*.jsx' : ''}}`));
                const technologies = [...(sourcesOf.has(root) ? ['typescript'] : []), ...(publishable ? ['npm'] : []), ...(hasWorkerConfig ? ['cloudflare'] : [])];
                return {
                    ...((manifest !== undefined || Array.isReadonlyArrayNonEmpty(targets)) && {
                        projects: { [root]: { ...(publishable && { release: {} }), metadata: { ...(technologies.length > 0 && { technologies }), ...(member !== undefined && { platforms: member.platforms }), ...(buildFiles.length > 0 && { buildFiles }) }, targets } },
                    }),
                    externalNodes: { ...own.externalNodes, ...Record.fromIterableBy(catalog, Struct.get('name')) },
                    edges: [...(member?.edges ?? []), ...own.edges],
                    sources: Array.dedupe([
                        ...(member === undefined ? [] : catalogFiles),
                        ...(member?.unlinked === true ? [`**/${NxWorkspace.MANIFESTS[0]}`] : []),
                        ...own.sources,
                        ...stylelintParts.flatMap(Struct.get('sources')),
                        ...generatedParts.flatMap(Struct.get('sources')),
                        ...Option.toArray(harness).flatMap(({ loaded }) => loaded.map(escapeGlob)),
                    ]),
                    folders,
                    listings: [...listings, SOLUTION, ...Array.fromNullishOr(context.options.stylelintConfig).map(escapeGlob), ...Option.toArray(harnessEntry).map((entry) => escapeGlob(posix.join(root, entry)))],
                    installed: Array.dedupe([...own.installed, ...stylelintParts.flatMap(Struct.get('installed')), ...generatedParts.flatMap(Struct.get('installed')), ...Array.fromNullishOr(publint)]),
                };
            }),
        };
        return (file: string) => {
            const root = posix.dirname(file);
            const isManifest = posix.basename(file) === NxWorkspace.MANIFESTS[0];
            return Match.value({ inferred: owners.has(root) && (isManifest || !members.has(root)), workspace: isManifest && root === '.' }).pipe(
                Match.when({ inferred: false }, () => ({})),
                Match.when({ workspace: true }, () => handleNode.rootManifest()),
                Match.orElse(() => handleNode.project(root)),
            );
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
