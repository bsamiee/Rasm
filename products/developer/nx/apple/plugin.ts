import { basename, dirname, extname, join, relative, resolve } from 'node:path';
import process from 'node:process';
import { AggregateCreateNodesError, type CreateNodes, DependencyType, getOutputsForTargetAndConfiguration, type ProjectConfiguration, type RawProjectGraphDependency } from '@nx/devkit';
import { combineGlobPatterns, emitPluginWorkerLog, globWithWorkspaceContext, hashFile, workspaceDataDirectory } from '@nx/devkit/internal';
import { aggregated, anchored, caching, inferring, inside, joined, linking, manifested, type Verbs, within } from '@rasm/nx/inference';
import { run, spawned } from '@rasm/nx/runtime';
import { Array, Cause, Config, Effect, FileSystem, Glob, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import which from 'which';
import { Declared, Described, ENTITLEMENTS, INFO, MANIFEST, PACKAGED, type Package, packageEdges, packageParts, RESOLVED, Shipped, sources, swift } from '#/swift-package';
import { analyzer, BUILDER, CORE, Options, type Part, templated } from '#/targets';
import { Analyzed, xcodeParts } from '#/xcode-project';

// --- [TYPES] ---------------------------------------------------------------------------

interface Graph {
    readonly projects: readonly { readonly file: string; readonly technology: string; readonly project: ProjectConfiguration; readonly tools: Verbs }[];
    readonly edges: readonly RawProjectGraphDependency[];
    readonly buildFiles: Readonly<Record<string, readonly string[]>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = combineGlobPatterns(['*.xcodeproj/project.xcproj', '*.xcodeproj/project.pbxproj', '*.xcworkspace/contents.xcworkspacedata'].map((file) => `**/${file}`));
const MANIFESTS = combineGlobPatterns([MANIFEST, 'Package@swift-*.swift'].map((file) => `**/${file}`));
const READ = [FILES, MANIFESTS, ...['*.xcscheme', '*.xcconfig', '*.xctestplan', '*.entitlements', '*.plist'].map((file) => `**/${file}`)];
const HOST: NodeJS.Platform = 'darwin';

// --- [MODELS] --------------------------------------------------------------------------

const Stamp = Schema.fromJsonString(Schema.Struct({ sources: Schema.Array(Schema.String), files: Schema.Record(Schema.String, Schema.String) })).annotate({
    description: 'The stamp the mise row nx-apple writes beside the core it builds: the workspace globs of the sources the core compiles, and the Nx hash of each file they matched',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const current = Effect.fnUntraced(function* (workspaceRoot: string, binary: string) {
    const stamp = `${binary}.hash`;
    return yield* FileSystem.FileSystem.use((fs) => fs.readFileString(stamp)).pipe(
        Effect.flatMap(Schema.decodeEffect(Stamp)),
        Effect.matchEffect({
            onFailure: () => Effect.succeed([relative(workspaceRoot, stamp)]),
            onSuccess: (stated) => Effect.promise(() => globWithWorkspaceContext(workspaceRoot, [...stated.sources])).pipe(Effect.map((found) => Array.union(found, Record.keys(stated.files)).filter((file) => stated.files[file] !== hashFile(join(workspaceRoot, file))))),
        }),
        Effect.filterOrFail(Array.isArrayEmpty, (named) => new Cause.UnknownError(named, `the ${CORE} core predates ${named.join(', ')}, ${BUILDER} rebuilds it`)),
    );
});

const analyze = Effect.fnUntraced(function* (
    workspaceRoot: string,
    options: Options,
    { files, manifests, containers }: Record<'files' | 'manifests' | 'containers', readonly string[]>,
    native: Option.Option<{ readonly developer: Option.Option<string>; readonly compiled: Result.Result<string, string>; readonly xcconfig: Option.Option<string> }>,
) {
    const fs = yield* FileSystem.FileSystem;
    const paths = new Set(files);
    const unsupported = files.filter((file) => basename(file) === 'project.pbxproj' && !paths.has(join(dirname(file), 'project.xcproj')));
    const markers = new Map(containers.map((file) => [dirname(file), file] as const));
    const marker = (container: string) => markers.get(container) ?? container;
    const listed = Effect.fnUntraced(function* (file: string) {
        const root = dirname(file);
        const shown = (...argv: readonly string[]) => Effect.map(swift(workspaceRoot, root)(...argv), (at) => relative(workspaceRoot, at.trim()));
        const packaged = fs.readFileString(join(workspaceRoot, root, PACKAGED)).pipe(
            Effect.flatMap(Schema.decodeEffect(Shipped)),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed({ files: [] })),
        );
        const read = yield* Effect.all(
            {
                manifest: Effect.flatMap(spawned(['swift', 'package', '--package-path', root, '--experimental-skip-acquiring-lock', 'describe', '--type', 'json'], { cwd: workspaceRoot }), Schema.decodeEffect(Described)),
                declared: Declared.read(workspaceRoot, root),
                debug: shown('build', '--show-bin-path'),
                release: shown('build', '--configuration', 'release', '--show-bin-path'),
                shipped: packaged,
            },
            { concurrency: 'unbounded', mode: 'result' },
        );
        const {
            manifest,
            declared,
            shipped: { files: shipped },
            ...bins
        } = yield* Effect.fromResult(Result.all(read));
        const held = (named: (module: string) => string) => {
            const expected = manifest.targets.map((module) => [module.name, join(root, module.path, named(module.name))] as const);
            return Effect.filter(expected, ([, at]) => fs.exists(join(workspaceRoot, at)), { concurrency: 'unbounded' }).pipe(Effect.map(Record.fromEntries));
        };
        const [plists, entitled] = yield* Effect.all([held(() => INFO), held((module) => `${module}${ENTITLEMENTS}`)], { concurrency: 'unbounded' });
        return { file, root, manifest, declared, bins, shipped, plists, entitled } satisfies Package;
    });
    const [info, [readable, failed], analysis] = yield* Effect.all(
        [
            Effect.when(Effect.option(spawned(['swift', '-print-target-info'], { cwd: workspaceRoot })), Effect.succeed(Array.isReadonlyArrayNonEmpty(manifests))).pipe(Effect.map(Option.flatten)),
            Effect.partition(manifests, (file) => Effect.mapError(listed(file), (error): [string, Error] => [file, error]), { concurrency: 'unbounded' }),
            Effect.transposeOption(
                Option.map(native, ({ developer, compiled }) =>
                    Effect.fromOption(developer).pipe(
                        Effect.flatMap((path) => fs.stat(join(path, 'usr', 'bin', 'xcodebuild'))),
                        Effect.mapError(() => 'xcodebuild is absent on this host'),
                        Effect.andThen(Effect.fromResult(compiled)),
                        Effect.flatMap((at) => spawned([at, 'analyze', ...containers], { cwd: workspaceRoot })),
                        Effect.flatMap(Schema.decodeEffect(Analyzed)),
                        Effect.catchTag('SchemaError', ({ message }) => Effect.fail(`the ${CORE} core reports in a form this plugin does not read, ${BUILDER} rebuilds it: ${message}`)),
                        Effect.result,
                    ),
                ),
            ),
        ],
        { concurrency: 'unbounded' },
    );
    const [packages, unreadable] = Option.isSome(info) ? ([readable, failed] as const) : ([[], []] as const);
    const described = new Map(packages.map((swiftPackage) => [resolve(workspaceRoot, swiftPackage.root), swiftPackage] as const));
    const local = (at: string) => Option.fromUndefinedOr(described.get(resolve(workspaceRoot, at)));
    const [reasons, errors] = Array.partition(Option.toArray(Option.flatMap(analysis, Result.getFailure)), (failure) => (Predicate.isString(failure) ? Result.succeed(failure) : Result.fail(failure)));
    const analyzed = Option.getOrElse(Option.flatMap(analysis, Result.getSuccess), () => Analyzed.make({ containers: [], failures: {} }));
    const workspaces = analyzed.containers.filter((container) => basename(marker(container.path)) === 'contents.xcworkspacedata');
    const built = (at: string) => {
        const owners = workspaces.filter((workspace) => workspace.projects.includes(at));
        return Predicate.isTupleOf(owners, 1) ? owners[0].path : at;
    };
    const unread = [...(Option.isNone(info) && Array.isReadonlyArrayNonEmpty(manifests) ? [`No project is inferred from ${manifests.join(', ')}: swift is absent on this host`] : []), ...reasons.map((reason) => `No Xcode target is inferred from ${containers.join(', ')}: ${reason}`)];
    const broken: readonly [string, Error][] = [
        ...unreadable,
        ...errors.flatMap((error) => containers.map((file): [string, Error] => [file, error])),
        ...Record.collect(analyzed.failures, (at, reason): [string, Error] => [marker(at), new Cause.UnknownError(at, reason)]),
        ...unsupported.map((file): [string, Error] => [file, new Cause.UnknownError(file, `${file} has no reader, and no project.xcproj sits beside it`)]),
    ];
    const nested = packages
        .flatMap((owner) => owner.manifest.targets.map((module) => ({ owner: owner.file, folder: join(owner.root, module.path) })))
        .flatMap(({ owner, folder }) => manifests.filter((other) => other !== owner && inside(folder)(dirname(other))).map((inner) => `${inner} sits inside a target folder of ${owner}, so SwiftPM compiles it into that target`));
    yield* Effect.forEach([...unread, ...nested], (warning) => Effect.sync(() => emitPluginWorkerLog('warn', warning)), { discard: true });
    const configured = Option.toArray(Option.flatMap(native, Struct.get('xcconfig'))).flatMap((at) => templated(relative(workspaceRoot, at)));
    const linkedSources = (container: Analyzed['containers'][number]) => container.projects.flatMap((at) => Option.match(local(at), { onNone: () => [], onSome: (swiftPackage) => sources(swiftPackage, described, Record.get(container.products, at)) })).filter((input) => !input.endsWith(RESOLVED));
    const titled = (container: Analyzed['containers'][number]) => {
        const packaging = extname(container.path) === '.xcworkspace' ? Array.dedupe(container.schemes.filter((scheme) => scheme.containers.some((at) => Option.isSome(local(at)))).map(Struct.get('name'))) : [];
        return Predicate.isTupleOf(packaging, 1) ? packaging[0] : basename(container.path, extname(container.path));
    };
    const owning = new Map(analyzed.containers.flatMap((container) => Array.getSomes(container.schemes.flatMap(Struct.get('containers')).map(local)).map((swiftPackage) => [swiftPackage, container] as const)));
    const packaged = (at: string) => Option.map(local(at), (swiftPackage) => UndefinedOr.map(owning.get(swiftPackage), titled) ?? swiftPackage.manifest.name);
    const located = (container: Analyzed['containers'][number]) =>
        Option.map(
            Array.findFirst(analyzed.containers.filter(({ path }) => built(path) === container.path).flatMap(Struct.get('schemes')), (scheme) => scheme.containers.some((at) => Option.isNone(local(at)))),
            Struct.get('name'),
        );
    const xcode = new Map(
        analyzed.containers.map(
            (container) =>
                [container, xcodeParts(options, marker(container.path), container, titled(container), Array.dedupe([...container.inputs.flatMap(templated), ...configured, ...linkedSources(container)]), built(container.path), located(container), packaged, relative(workspaceRoot, workspaceDataDirectory))] as const,
        ),
    );
    const covered = new Map([...owning].flatMap(([swiftPackage, container]) => Array.fromNullishOr(xcode.get(container)).map((part) => [swiftPackage, part] as const)));
    const parts: readonly Part[] = [...packages.flatMap((swiftPackage) => packageParts(options, swiftPackage, described, covered)), ...xcode.values()];
    const [settled, conflicts] = Record.partition(Array.groupBy(parts, Struct.get('root')), (group) => (new Set(group.map(Struct.get('name'))).size > 1 ? Result.fail(group) : Result.succeed(group)));
    const merged = Record.collect(settled, (root, group) => {
        const { name, file, technologies } = Array.headNonEmpty(group);
        const release = Array.findFirst(group, (part) => Option.fromUndefinedOr(part.release));
        const project: ProjectConfiguration = {
            root,
            name,
            metadata: { technologies: Array.dedupe(group.flatMap((part) => part.technologies)) },
            tags: [...Option.toArray(Option.as(release, 'release')), `os:${HOST}`],
            ...Option.getOrUndefined(Option.bindTo(release, 'release')),
            targets: Record.getSomes({ 'nx-release-publish': Array.findFirst(group, (part) => Option.fromUndefinedOr(part.published)) }),
        };
        return { file, technology: Array.headNonEmpty(technologies), project, tools: Array.map(group, (part) => part.tools).reduce(joined) };
    });
    return {
        graph: {
            projects: merged,
            edges: packages.flatMap((swiftPackage) => packageEdges(swiftPackage, described, covered)),
            buildFiles: Record.fromIterableWith(xcode, ([container, part]) => [part.root, container.buildFiles]),
        } satisfies Graph,
        failures: [...broken, ...Record.collect(conflicts, (root, group): [string, Error] => [Array.headNonEmpty(group).file, new Cause.UnknownError(group, `${root} holds projects named ${group.map((part) => part.name).join(' and ')}`)])],
        partial: unread.length > 0,
    };
});

const produced = (projects: Readonly<Record<string, ProjectConfiguration>>, built: Array.NonEmptyReadonlyArray<{ readonly source: string; readonly at: string }>) => {
    const declared = Record.collect(projects, (name, data) =>
        Record.collect(
            Record.filter(data.targets ?? {}, ({ outputs }) => outputs !== undefined),
            (target, { configurations = {} }) => ({ name, data, target, configurations }),
        ),
    ).flat();
    const outputs = declared.flatMap(({ name, data, target, configurations }) =>
        [{}, ...Record.keys(configurations).map((configuration) => ({ configuration }))]
            .flatMap((selected) => getOutputsForTargetAndConfiguration({ project: name, target, ...selected }, {}, { name, type: 'lib', data }))
            .filter((output) => !output.startsWith('!'))
            .map((output) => ({ root: data.root, output, covering: Glob.make(`${output}{,/**}`, { dot: true }) })),
    );
    return built.flatMap(({ source, at }) => Array.dedupe(outputs.filter(({ output, covering }) => Glob.match(covering, at) || inside(at)(output)).map(Struct.get('root'))).map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { link, createDependencies } = linking();

const createNodes: CreateNodes = [
    FILES,
    inferring(Options, run, function* (matched, settings, { workspaceRoot }) {
        const files = process.platform === HOST ? [...matched, ...(yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, [MANIFESTS])))].toSorted() : [];
        const containers = files.filter((file) => basename(file) === 'project.xcproj' || (basename(file) === 'contents.xcworkspacedata' && extname(dirname(dirname(file))) !== '.xcodeproj'));
        const manifests = files.filter((file) => basename(file) === MANIFEST);
        const [developer, driver, xcode] = yield* Effect.all(
            [
                Effect.when(
                    Effect.option(Effect.firstSuccessOf([Config.String('DEVELOPER_DIR'), FileSystem.FileSystem.use((fs) => fs.readLink('/var/db/xcode_select_link')), Effect.map(spawned(['xcode-select', '--print-path'], { cwd: workspaceRoot }), (at) => at.trim())])),
                    Effect.succeed(Array.isReadonlyArrayNonEmpty(manifests) || Array.isReadonlyArrayNonEmpty(containers)),
                ).pipe(Effect.map(Option.flatten)),
                Effect.when(
                    Effect.promise(() => which('swift', { nothrow: true })),
                    Effect.succeed(Array.isReadonlyArrayNonEmpty(manifests)),
                ).pipe(Effect.map(Option.flatMap(Option.fromNullOr))),
                Effect.when(
                    Effect.all(
                        {
                            compiled: Effect.result(Effect.mapError(analyzer, ({ message }) => message)),
                            xcconfig: Config.option(Config.String('XCODE_XCCONFIG_FILE')),
                        },
                        { concurrency: 'unbounded' },
                    ),
                    Effect.succeed(Array.isReadonlyArrayNonEmpty(containers)),
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const native = Option.map(xcode, (held) => ({ ...held, developer }));
        const compiled = xcode.pipe(Option.map(Struct.get('compiled')), Option.flatMap(Result.getSuccess));
        yield* Effect.forEach(Option.toArray(Option.filter(compiled, (binary) => within(relative(workspaceRoot, binary)))), (binary) => current(workspaceRoot, binary), { discard: true });
        const stamps = [
            ...Option.toArray(Option.flatMap(xcode, Struct.get('xcconfig'))),
            ...Option.toArray(developer).flatMap((path) => [path, ...Array.fromNullishOr(hashFile(join(path, '..', 'version.plist')))]),
            ...[...Option.toArray(driver), ...Option.toArray(compiled)].flatMap((file) => [file, ...Array.fromNullishOr(hashFile(file))]),
            ...Option.toArray(yield* Config.option(Config.String('TOOLCHAINS'))),
            ...manifests.flatMap((file) => Array.fromNullishOr(hashFile(join(workspaceRoot, dirname(file), PACKAGED)))),
        ];
        const pass = yield* caching<{ readonly sources: readonly string[]; readonly graph: Graph; readonly failures: readonly [string, Error][]; readonly partial: boolean }>({
            name: 'apple.hash',
            modules: [import.meta.url, import.meta.resolve('#/swift-package'), import.meta.resolve('#/targets'), import.meta.resolve('#/xcode-project')],
            options: settings,
            extra: () => Effect.succeed([...stamps, ...files]),
            keep: ({ failures, partial }) => failures.length === 0 && !partial,
        });
        const read = yield* pass.recall(
            FILES,
            Effect.map(analyze(workspaceRoot, settings, { files, manifests, containers }, native), (analysis) => ({ ...analysis, sources: READ })),
        );
        const built = Record.collect(read.graph.buildFiles, (root, held) => held.map((at) => ({ source: root, at }))).flat();
        yield* link(workspaceRoot, ({ projects }) => Array.match(built, { onEmpty: () => read.graph.edges, onNonEmpty: (held) => [...read.graph.edges, ...produced(projects, held)] }));
        const anchor = anchored(workspaceRoot);
        const [placed, unread] = yield* Effect.partition(
            read.graph.projects,
            ({ file, technology, project, tools }) =>
                Effect.mapBoth(manifested(workspaceRoot, project.root), {
                    onFailure: (error): [string, Error] => [file, error],
                    onSuccess: (stated) => ({ file, project: { ...project, targets: aggregated(tools, stated, technology, anchor, project.targets) } }),
                }),
            { concurrency: 'unbounded' },
        );
        const results = Record.collect(Array.groupBy(placed, Struct.get('file')), (file, group) => [file, { projects: Record.fromIterableWith(group, ({ project }) => [project.root, project] as const) }] as const);
        const failures = [...read.failures, ...unread];
        return yield* failures.length === 0 ? Effect.succeed(results) : Effect.fail(new AggregateCreateNodesError(failures, results));
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
