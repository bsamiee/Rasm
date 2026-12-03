import { basename, dirname, extname, join, relative, resolve } from 'node:path';
import process from 'node:process';
import { AggregateCreateNodesError, type CreateNodes, DependencyType, getOutputsForTargetAndConfiguration, type ProjectConfiguration, type RawProjectGraphDependency } from '@nx/devkit';
import { combineGlobPatterns, emitPluginWorkerLog, hashFile } from '@nx/devkit/internal';
import { globbed, inside, within } from '@rasm/nx/files';
import { aggregated, anchored, caching, inferring, joined, linking, manifested } from '@rasm/nx/inference';
import { run, spawned } from '@rasm/nx/runtime';
import { Array, Cause, Config, Effect, FileSystem, Function, Glob, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import which from 'which';
import { Declared, Described, ENTITLEMENTS, INFO, MANIFEST, PACKAGED, type Package, packageEdges, packageParts, Shipped, sources, swift } from '#/swift-package';
import { analyzer, BUILDER, CORE, Options, type Part, templated } from '#/targets';
import { Analyzed, xcodeParts } from '#/xcode-project';

// --- [TYPES] ---------------------------------------------------------------------------

interface Printed extends Pick<Package, 'bins'> {
    readonly sources: readonly string[];
    readonly installed: readonly string[];
    readonly manifest: string;
    readonly declared: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = combineGlobPatterns(['*.xcodeproj/project.xcproj', '*.xcodeproj/project.pbxproj', '*.xcworkspace/contents.xcworkspacedata'].map((file) => `**/${file}`));
const MANIFESTS = combineGlobPatterns([MANIFEST, 'Package@swift-*.swift'].map((file) => `**/${file}`));
const READ = [FILES, ...['*.xcscheme', '*.xcconfig', '*.xctestplan', '*.entitlements', '*.plist'].map((file) => `**/${file}`)];
const HOST: NodeJS.Platform = 'darwin';

// --- [MODELS] --------------------------------------------------------------------------

const Stamp = Schema.fromJsonString(Schema.Struct({ sources: Schema.Array(Schema.String), files: Schema.Record(Schema.String, Schema.String) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const current = Effect.fnUntraced(function* (workspaceRoot: string, binary: string) {
    const stamp = `${binary}.hash`;
    const named = yield* Option.match(
        yield* FileSystem.FileSystem.use((fs) => fs.readFileString(stamp)).pipe(
            Effect.flatMap(Schema.decodeEffect(Stamp)),
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            Effect.catchTag('SchemaError', () => Effect.succeedNone),
        ),
        {
            onNone: () => Effect.succeed([relative(workspaceRoot, stamp)]),
            onSome: (stated) => globbed(workspaceRoot, [...stated.sources]).pipe(Effect.map((found) => Array.union(found, Record.keys(stated.files)).filter((file) => stated.files[file] !== hashFile(join(workspaceRoot, file))))),
        },
    );
    return yield* Effect.when(new Cause.UnknownError(named, `the ${CORE} core predates ${named.join(', ')}, ${BUILDER} rebuilds it`), Effect.succeed(Array.isReadonlyArrayNonEmpty(named)));
});

const assemble = Effect.fnUntraced(function* (
    workspaceRoot: string,
    options: Options,
    { files, manifests, containers }: Record<'files' | 'manifests' | 'containers', readonly string[]>,
    printed: ReadonlyMap<string, Result.Result<Printed, Error>>,
    analysis: Option.Option<Result.Result<Analyzed, Error>>,
    xcconfig: Option.Option<string>,
) {
    const fs = yield* FileSystem.FileSystem;
    const paths = new Set(files);
    const unsupported = files.filter((file) => basename(file) === 'project.pbxproj' && !paths.has(join(dirname(file), 'project.xcproj')));
    const markers = new Map(containers.map((file) => [dirname(file), file] as const));
    const marker = (container: string) => markers.get(container) ?? container;
    const decoded = Effect.fnUntraced(function* (file: string, read: Printed) {
        const root = dirname(file);
        const [manifest, declared, { files: shipped }] = yield* Effect.all(
            [
                Schema.decodeEffect(Described)(read.manifest),
                Schema.decodeEffect(Declared)(read.declared),
                fs.readFileString(join(workspaceRoot, root, PACKAGED)).pipe(
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('{}')),
                    Effect.flatMap(Schema.decodeEffect(Shipped)),
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const held = (named: (module: string) => string) => {
            const expected = manifest.targets.map((module) => [module.name, join(root, module.path, named(module.name))] as const);
            return Effect.filter(expected, ([, at]) => fs.exists(join(workspaceRoot, at)), { concurrency: 'unbounded' }).pipe(Effect.map(Record.fromEntries));
        };
        const [plists, entitled] = yield* Effect.all([held(() => INFO), held((module) => `${module}${ENTITLEMENTS}`)], { concurrency: 'unbounded' });
        return { file, root, manifest, declared, bins: read.bins, shipped, plists, entitled } satisfies Package;
    });
    const [packages, failed] = yield* Effect.partition(
        [...printed],
        ([file, read]) =>
            Effect.mapError(
                Effect.flatMap(Effect.fromResult(read), (held) => decoded(file, held)),
                (error): [string, Error] => [file, error],
            ),
        { concurrency: 'unbounded' },
    );
    const [absent, unreadable] = Array.partition(failed, (failure) => (Cause.isNoSuchElementError(failure[1]) ? Result.succeed(failure) : Result.fail(failure)));
    const described = new Map(packages.map((swiftPackage) => [resolve(workspaceRoot, swiftPackage.root), swiftPackage] as const));
    const local = (at: string) => Option.fromUndefinedOr(described.get(resolve(workspaceRoot, at)));
    const [reasons, errors] = Array.partition(Option.toArray(Option.flatMap(analysis, Result.getFailure)), (failure) => (Cause.isNoSuchElementError(failure) ? Result.succeed(failure.message) : Result.fail(failure)));
    const analyzed = Option.getOrElse(Option.flatMap(analysis, Result.getSuccess), () => Analyzed.make({ containers: [], failures: {} }));
    const workspaces = analyzed.containers.filter((container) => extname(container.path) === '.xcworkspace');
    const built = (at: string) => {
        const owners = workspaces.filter((workspace) => workspace.projects.includes(at));
        return Predicate.isTupleOf(owners, 1) ? owners[0].path : at;
    };
    const unread = [
        ...Record.collect(
            Array.groupBy(absent, ([, error]) => error.message),
            (reason, group) => `No project is inferred from ${group.map(([file]) => file).join(', ')}: ${reason}`,
        ),
        ...reasons.map((reason) => `No Xcode target is inferred from ${containers.join(', ')}: ${reason}`),
    ];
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
    const configured = Option.toArray(xcconfig).flatMap((at) => templated(relative(workspaceRoot, at)));
    const linkedSources = (container: Analyzed['containers'][number]) => container.projects.flatMap((at) => Option.match(local(at), { onNone: () => [], onSome: (swiftPackage) => sources(swiftPackage, described, Record.get(container.products, at)) }));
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
                [
                    container,
                    xcodeParts(
                        options,
                        marker(container.path),
                        container,
                        titled(container),
                        Array.dedupe([...container.inputs.flatMap(templated), ...configured, ...linkedSources(container)]),
                        built(container.path),
                        located(container),
                        packaged,
                        relative(workspaceRoot, workspaceDataDirectoryForWorkspace(workspaceRoot)),
                    ),
                ] as const,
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
        projects: merged,
        edges: packages.flatMap((swiftPackage) => packageEdges(swiftPackage, described, covered)),
        buildFiles: Record.fromIterableWith(xcode, ([container, part]) => [part.root, container.buildFiles]),
        failures: [...broken, ...Record.collect(conflicts, (root, group): [string, Error] => [Array.headNonEmpty(group).file, new Cause.UnknownError(group, `${root} holds projects named ${group.map((part) => part.name).join(' and ')}`)])],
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
        const files = process.platform === HOST ? [...matched, ...(yield* globbed(workspaceRoot, [MANIFESTS]))].toSorted() : [];
        const containers = files.filter((file) => basename(file) === 'project.xcproj' || (basename(file) === 'contents.xcworkspacedata' && extname(dirname(dirname(file))) !== '.xcodeproj'));
        const manifests = files.filter((file) => basename(file) === MANIFEST);
        const fs = yield* FileSystem.FileSystem;
        const [developer, driver, xcode] = yield* Effect.all(
            [
                Effect.when(
                    Effect.option(Effect.firstSuccessOf([Config.String('DEVELOPER_DIR'), fs.readLink('/var/db/xcode_select_link'), Effect.map(spawned(['xcode-select', '--print-path'], { cwd: workspaceRoot }), (at) => at.trim())])),
                    Effect.succeed(Array.isReadonlyArrayNonEmpty(manifests) || Array.isReadonlyArrayNonEmpty(containers)),
                ).pipe(Effect.map(Option.flatten)),
                Effect.when(
                    Effect.promise(() => which('swift', { nothrow: true })),
                    Effect.succeed(Array.isReadonlyArrayNonEmpty(manifests)),
                ).pipe(Effect.map(Option.flatMap(Option.fromNullOr))),
                Effect.when(
                    Effect.all(
                        {
                            compiled: Effect.result(analyzer),
                            xcconfig: Config.option(Config.String('XCODE_XCCONFIG_FILE')),
                        },
                        { concurrency: 'unbounded' },
                    ),
                    Effect.succeed(Array.isReadonlyArrayNonEmpty(containers)),
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const compiled = xcode.pipe(Option.map(Struct.get('compiled')), Option.flatMap(Result.getSuccess));
        yield* Effect.forEach(Option.toArray(Option.filter(compiled, (binary) => within(relative(workspaceRoot, binary)))), (binary) => current(workspaceRoot, binary), { discard: true });
        const toolchains = yield* Config.option(Config.String('TOOLCHAINS'));
        const [packaging, reporting] = yield* Effect.all([
            caching<Printed>({ name: 'apple-packages.hash', modules: [import.meta.url, import.meta.resolve('#/swift-package')], extra: () => Effect.succeed([...Option.toArray(developer), ...Option.toArray(driver), ...Option.toArray(toolchains)]) }),
            caching<{ readonly sources: readonly string[]; readonly installed: readonly string[]; readonly report: Analyzed }>({
                name: 'apple-containers.hash',
                modules: [import.meta.url, import.meta.resolve('#/xcode-project')],
                extra: () => Effect.succeed(manifests),
                keep: ({ report }) => Record.isEmptyRecord(report.failures),
            }),
        ]);
        const probed = yield* spawned(['swift', '-print-target-info'], { cwd: workspaceRoot }).pipe(
            Effect.option,
            Effect.filterOrFail(Option.isSome, () => new Cause.NoSuchElementError('swift is absent on this host')),
            Effect.cached,
        );
        const read = (file: string) => {
            const root = dirname(file);
            const shown = (...argv: readonly string[]) => Effect.map(swift(workspaceRoot, root)('build', ...argv, '--show-bin-path'), (at) => relative(workspaceRoot, at.trim()));
            return Effect.all(
                {
                    manifest: swift(workspaceRoot, root)('package', 'describe', '--type', 'json'),
                    declared: swift(workspaceRoot, root)('package', 'dump-package'),
                    debug: shown(),
                    release: shown('--configuration', 'release'),
                },
                { concurrency: 'unbounded', mode: 'result' },
            ).pipe(
                Effect.flatMap((spawns) => Effect.fromResult(Result.all(spawns))),
                Effect.map(({ manifest, declared, ...bins }) => ({ manifest, declared, bins, sources: [file, join(root, 'Package@swift-*.swift')], installed: [...Option.toArray(developer).map((path) => join(path, '..', 'version.plist')), ...Option.toArray(driver)] })),
            );
        };
        const printed = yield* packaging.recallAll(manifests, (missed) =>
            Effect.map(
                Effect.forEach(missed, (file) => Effect.result(Effect.andThen(probed, read(file))), { concurrency: 'unbounded' }),
                (results) => new Map(Array.zip(missed, results)),
            ),
        );
        const reported = (at: string) =>
            spawned([at, 'analyze', ...containers], { cwd: workspaceRoot }).pipe(
                Effect.flatMap(Schema.decodeEffect(Analyzed)),
                Effect.catchTag('SchemaError', ({ message }) => new Cause.NoSuchElementError(`the ${CORE} core reports in a form this plugin does not read, ${BUILDER} rebuilds it: ${message}`)),
                Effect.map((report) => ({ report, sources: READ, installed: [at] })),
            );
        const analysis = yield* Effect.transposeOption(
            Option.map(xcode, (held) =>
                Option.match(developer, { onNone: () => Effect.succeed(false), onSome: (path) => fs.exists(join(path, 'usr', 'bin', 'xcodebuild')) }).pipe(
                    Effect.filterOrFail(Function.identity, () => new Cause.NoSuchElementError('xcodebuild is absent on this host')),
                    Effect.andThen(Effect.fromResult(held.compiled)),
                    Effect.flatMap((at) => reporting.recall(FILES, reported(at))),
                    Effect.map(Struct.get('report')),
                    Effect.result,
                ),
            ),
        );
        const graph = yield* assemble(workspaceRoot, settings, { files, manifests, containers }, printed, analysis, Option.flatMap(xcode, Struct.get('xcconfig')));
        const built = Record.collect(graph.buildFiles, (root, held) => held.map((at) => ({ source: root, at }))).flat();
        yield* link(workspaceRoot, ({ projects }) => Array.match(built, { onEmpty: () => graph.edges, onNonEmpty: (held) => [...graph.edges, ...produced(projects, held)] }));
        const anchor = anchored(workspaceRoot);
        const [placed, unread] = yield* Effect.partition(
            graph.projects,
            ({ file, technology, project, tools }) =>
                Effect.mapBoth(manifested(workspaceRoot, project.root), {
                    onFailure: (error): [string, Error] => [file, error],
                    onSuccess: ({ stated }) => ({ file, project: { ...project, targets: aggregated(tools, stated, technology, anchor, project.targets) } }),
                }),
            { concurrency: 'unbounded' },
        );
        const results = Record.collect(Array.groupBy(placed, Struct.get('file')), (file, group) => [file, { projects: Record.fromIterableWith(group, ({ project }) => [project.root, project] as const) }] as const);
        const failures = [...graph.failures, ...unread];
        return yield* failures.length === 0 ? Effect.succeed(results) : Effect.fail(new AggregateCreateNodesError(failures, results));
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
