import { basename, dirname, join, posix, relative } from 'node:path';
import { type CreateDependencies, type CreateNodes, createNodesFromFiles, DependencyType, detectPackageManager, normalizePath, type ProjectConfiguration, type RawProjectGraphDependency, readJsonFile } from '@nx/devkit';
import { createProjectRootMappingsFromProjectConfigurations, findProjectForPath, getCatalogManager, getLockFileName, globWithWorkspaceContext, hashObject, isRelativePath, mergeTargetConfigurations } from '@nx/devkit/internal';
import { anchored, below, caching, inferring, inside, child, projected, Root, tagged } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Cause, Combiner, Effect, FileSystem, Function, Match, Option, Order, Predicate, Record, Result, Schema, Struct } from 'effect';
import npa from 'npm-package-arg';
import { linted } from '#/eslint';
import { compiled, CONFIG, Declared, type Lint, programmed } from '#/programs';
import { CLOUDFLARE, loaded, MANIFEST, resolvable, Supported, tarball, worker, workspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECT = 'project.json';
const OXLINT = { files: '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}', configs: ['.oxlintrc.json', '.oxlintrc.jsonc', 'oxlint.config.ts'], backends: ['tsrs', 'oxlint-tsgolint'] } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Oxlintrc = Schema.Struct({ jsPlugins: Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))) }).annotate({
    description: 'The jsPlugins row of an oxlint configuration: each plugin oxlint loads, a package name or a path relative to the configuration',
});

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.String),
    compiler: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('typescript'))),
    patches: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    knipConfig: Schema.optionalKey(Schema.String),
    supported: Supported.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
}).annotate({
    description:
        'outputPath: workspace folder the package manager packs each tarball to, {projectName} naming the project, absent packs into the package folder. compiler: npm package of the native TypeScript compiler whose tsc runs and whose ./sync API reads each tsconfig.json. patches: npm packages that patch that compiler, which every tsc target hashes beside it as external dependencies. knipConfig: workspace file knip reads its configuration from through --config, absent leaving knip to find its own. supported: pinned names whose upgrade--<manager> moves stay among the versions an installed package lists',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const merged = Option.makeReducer(Combiner.make<ProjectConfiguration>((prior, next) => ({ ...prior, ...next, targets: Record.union(prior.targets ?? {}, next.targets ?? {}, (base, target) => mergeTargetConfigurations(target, base)) })));

const looked = <A, E>(table: ReadonlyMap<string, Result.Result<A, E>>, at: string) => Effect.flatMap(Effect.fromNullishOr(table.get(at)), Effect.fromResult);

const oxlinted = Effect.fnUntraced(function* (workspaceRoot: string, roots: readonly string[]) {
    const nested = roots.filter((root) => root !== '.');
    const [configs, unowned] = yield* Effect.promise(() =>
        Promise.all([
            globWithWorkspaceContext(
                workspaceRoot,
                OXLINT.configs.map((name) => posix.join('**', name)),
            ),
            globWithWorkspaceContext(
                workspaceRoot,
                [OXLINT.files],
                nested.map((root) => posix.join(root, '**')),
            ),
        ]),
    );
    const governing = yield* Effect.forEach(
        configs,
        Effect.fnUntraced(function* (config) {
            const { jsPlugins } = /\.jsonc?$/u.test(config)
                ? yield* Effect.try({ try: () => readJsonFile<object>(join(workspaceRoot, config)), catch: (cause) => new Cause.UnknownError(cause, `${config} does not parse as an oxlint configuration`) }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Oxlintrc)))
                : Oxlintrc.make({ jsPlugins: [] });
            const [local, named] = Array.partition(jsPlugins, (plugin) => {
                const specifier = Predicate.isString(plugin) ? plugin : plugin.specifier;
                return isRelativePath(specifier) ? Result.succeed(posix.join(posix.dirname(config), specifier)) : Result.fail(npa(specifier).name ?? specifier);
            });
            return { config, files: [config, ...local], named };
        }),
    );
    const backends = OXLINT.backends.filter((name) => resolvable(name, join(workspaceRoot, MANIFEST)));
    return (root: string): Lint => {
        const held = governing.filter(({ config }) => root === '.' || inside(posix.dirname(config))(root) || inside(root)(config));
        return {
            paths: root === '.' ? unowned : ['.'],
            nested: root === '.' ? [] : nested.filter(below(root)).map((at) => posix.relative(root, at)),
            inputs: [...Array.cartesianWith(['{workspaceRoot}'], [...(root === '.' ? unowned : []), ...held.flatMap(Struct.get('files'))], posix.join), ...(root === '.' ? [] : [posix.join('{projectRoot}', OXLINT.files)])],
            packages: Array.dedupe(['oxlint', ...backends, ...held.flatMap(Struct.get('named'))]),
        };
    };
});

const nodes = inferring(Options, run, function* (files, settings, context) {
    const { workspaceRoot } = context;
    const [listed, anchor] = [new Set(files), anchored(workspaceRoot)];
    const held = new Set(Array.dedupe(files.map(dirname)).filter(Predicate.and((root: string) => root !== '.', anchor.holds)));
    const workers = yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, [`**/${CLOUDFLARE}`]));
    const nested = [...files, ...workers].filter((file) => file === MANIFEST || (file === CONFIG && listed.has(MANIFEST)) || held.has(dirname(file)));
    const anchors = new Set(Object.values(Array.groupBy(nested, dirname)).map(Array.min(Order.String)));
    const manager = detectPackageManager(workspaceRoot);
    const synced = resolvable('@nx/js', join(workspaceRoot, MANIFEST));
    const configured = yield* caching<{ readonly sources: readonly string[]; readonly installed: readonly string[] }>({ name: 'typescript-cloudflare.hash', modules: [import.meta.resolve('#/workspace')], options: settings });
    const manifests = new Map(yield* Effect.forEach(Array.dedupe(nested.map(dirname)), (root) => loaded(workspaceRoot, root), { concurrency: 'unbounded' }));
    const programs = yield* programmed(workspaceRoot, settings.compiler, settings, held, nested);
    const linters = Array.filterMap([...programs], ([config, program]) => (Result.isSuccess(program) && Array.isReadonlyArrayNonEmpty(program.success.commands) ? Result.succeed(dirname(config)) : Result.failVoid));
    const oxlint = yield* Effect.when(oxlinted(workspaceRoot, linters), Effect.succeed(resolvable('oxlint', join(workspaceRoot, MANIFEST))));
    const standalone = yield* Effect.findFirst(listed.has(MANIFEST) ? ['src', 'lib'] : [], (at) => FileSystem.FileSystem.use((fs) => fs.exists(join(workspaceRoot, at))));
    const lints = yield* linted(workspaceRoot, settings.compiler, anchor.exec, resolvable('eslint', join(workspaceRoot, MANIFEST)) ? [...[...held].map((root) => ({ root, scope: root })), ...Option.toArray(Option.map(standalone, (scope) => ({ root: '.', scope })))] : [], settings);
    const chained = (root: string) => Array.fromOption(Option.flatMap(Option.fromUndefinedOr(programs.get(posix.join(root, CONFIG))), Option.getSuccess)).flatMap(({ chain }) => Array.cartesianWith(['{workspaceRoot}'], chain.filter(Predicate.not(child(root))), posix.join));
    const compiler = (root: string) => {
        const program = programs.get(posix.join(root, CONFIG));
        return program !== undefined && Result.isSuccess(program) && Array.isReadonlyArrayNonEmpty(program.success.outputs) ? settings.compiler : undefined;
    };
    const read = Effect.fnUntraced(function* (file: string) {
        const root = dirname(file);
        const lint = Option.map(oxlint, Function.apply(root));
        const described = yield* looked(manifests, root);
        const linting = Option.map(
            Option.filter(Option.fromUndefinedOr(lints.get(root)), () => anchors.has(file) || root === '.'),
            ({ target, typed }) => projected(root, 'eslint', { check: { eslint: { ...target, inputs: [...(target.inputs ?? []), ...(typed ? chained(root) : [])] } } }, described.stated, anchor),
        );
        const branch = yield* Match.value({ file, name: basename(file) }).pipe(
            Match.when({ file: MANIFEST }, () => Effect.asSome(workspace(anchor, manager, settings, settings, described))),
            Match.when({ name: PROJECT }, () => Effect.succeedNone),
            Match.when({ name: CONFIG }, () => Effect.map(looked(programs, file), compiled(root, described.stated, [settings.compiler, ...settings.patches], synced, anchor, lint))),
            Match.when({ name: CLOUDFLARE }, () => Effect.when(worker(anchor, described.stated, file, configured.recall), Effect.succeed(resolvable('cf', join(workspaceRoot, file))))),
            Match.orElse(() => Effect.succeed(tarball(manager, settings.outputPath, described, root, tagged(context.nxJsonConfiguration), anchor, compiler(root)))),
        );
        return { projects: Record.getSomes({ [root]: merged.combine(linting, branch) }) };
    });
    return yield* Effect.promise(() => createNodesFromFiles((file) => run(Effect.provideService(read(file), Root, workspaceRoot)), nested, settings, context));
});

const aliased = Effect.fnUntraced(function* (workspaceRoot: string, projects: Record<string, ProjectConfiguration>) {
    const fs = yield* FileSystem.FileSystem;
    const pass = yield* caching<{ readonly sources: readonly string[]; readonly edges: RawProjectGraphDependency[] }>({ name: 'typescript-aliases.hash', modules: [import.meta.url] });
    const roots = createProjectRootMappingsFromProjectConfigurations(projects);
    const linked = (source: string, root: string, sourceFile: string) => (name: string) =>
        fs.realPath(join(workspaceRoot, root, 'node_modules', name)).pipe(
            Effect.map((real) => {
                const at = normalizePath(relative(workspaceRoot, real));
                const target = findProjectForPath(at, roots);
                return target !== null && target !== name && projects[target]?.root === at ? Result.succeed<RawProjectGraphDependency>({ source, target, type: DependencyType.static, sourceFile }) : Result.failVoid;
            }),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
        );
    const read = Effect.forEach(
        Record.toEntries(projects),
        ([source, { root }]) =>
            fs.readFileString(join(workspaceRoot, root, MANIFEST)).pipe(
                Effect.flatMap(Schema.decodeEffect(Declared)),
                Effect.map((declared) => Array.dedupe(Object.values(declared).flatMap(Record.keys))),
                Effect.flatMap((names) => Effect.filterMapEffect(names, linked(source, root, posix.join(root, MANIFEST)))),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])),
            ),
        { concurrency: 'unbounded' },
    );
    const manifests = Record.collect(projects, (_, { root }) => posix.join(root, MANIFEST));
    const sources = [getLockFileName(detectPackageManager(workspaceRoot)), ...(getCatalogManager(workspaceRoot)?.getCatalogDefinitionFilePaths() ?? []), ...manifests];
    return (yield* pass.recall(
        hashObject(Record.map(projects, Struct.get('root'))),
        Effect.map(read, (edges) => ({ sources, edges: edges.flat() })),
    )).edges;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [`**/{${CONFIG},${MANIFEST},${PROJECT}}`, nodes];

const createDependencies: CreateDependencies = (_, { projects, workspaceRoot }) => run(aliased(workspaceRoot, projects).pipe(Effect.provideService(Root, workspaceRoot)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
