import { dirname, join, relative } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { newestRelease } from '@rasm/nx/release/newest-release';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Cache, Cause, Console, DateTime, Effect, FileSystem, Formatter, Option, Predicate, Record, Schema, Semaphore, SemVer, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { runDeveloperTool } from '#/run-developer-tool';
import { SwiftPackage } from '#/swift-package';

// --- [TYPES] ---------------------------------------------------------------------------

const decodeTag = Schema.decodeUnknownResult(Schema.Struct({ tag: Schema.String, version: Schema.SemVerFromString, published: Schema.DateTimeUtcFromString }));

const Requirement = Schema.Struct({ package: Schema.String, url: Schema.String, from: Schema.SemVerFromString });

interface Node {
    readonly identity: string;
    readonly version: string;
    readonly path: string;
    readonly dependencies: readonly Node[];
}
const Node: Schema.Codec<Node> = Schema.Struct({ identity: Schema.String, version: Schema.String, path: Schema.String, dependencies: Schema.Array(Schema.suspend((): Schema.Codec<Node> => Node)) });
const decodeGraph = Schema.decodeEffect(Schema.fromJsonString(Node));

const ContainerUpgrade = Schema.Struct({ lock: Schema.String, packageLock: Schema.optionalKey(Schema.String), resolve: Schema.NonEmptyArray(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const descendants = (node: Node): readonly Node[] => [node, ...node.dependencies.flatMap(descendants)];

const boundOf = ({ url, from }: { readonly url: string; readonly from: string }) => new RegExp(String.raw`(?<=${RegExp.escape(Formatter.formatJson(url))}(?:(?!\.package\s*\()[^])*?)${RegExp.escape(Formatter.formatJson(from))}`, 'v');

const admits =
    (version: SemVer.SemVer) =>
    ({ lowerBound, upperBound }: Record.ReadonlyRecord<'lowerBound' | 'upperBound', SemVer.SemVer>): boolean =>
        (!SemVer.isPrerelease(version) || ((SemVer.isPrerelease(lowerBound) || SemVer.isPrerelease(upperBound)) && (SemVer.isPrerelease(upperBound) || !version.pipe(SemVer.release, SemVer.equals(upperBound))))) &&
        (SemVer.equals(version, lowerBound) || (SemVer.isGreaterThanOrEqualTo(version, lowerBound) && SemVer.isLessThan(version, upperBound)));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const upgradeExecutor = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        packages: executor.withDefault(Schema.Array(Schema.String), [], 'Package folders, each passed as --package-path'),
        requirements: executor.withDefault(Schema.Array(Requirement), [], 'Remote requirements with a range up to the next major or minor'),
        containers: executor.withDefault(Schema.Array(ContainerUpgrade), [], 'Xcode containers whose Package.resolved files are relinked and resolved after SwiftPM updates'),
    }).annotate({
        description:
            'Moves each remote requirement of Package.swift with a range up to the next major or minor to the highest semver tag of its repository inside the ranges every other package of the resolved graph states for it, holding and reporting a requirement whose newer tags a dependent excludes, updates Package.resolved via swift package update, and resolves Xcode container package dependencies',
    }),
    function* ({ packages, requirements, containers, dryRun }, { root, parallel, nxJsonConfiguration }) {
        const fs = yield* FileSystem.FileSystem;
        const shell = { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' } as const;
        const lookups = Semaphore.makeUnsafe(parallel);
        const scratch = (folder: string) => SwiftPackage.scratchPath(NxWorkspace.cacheRoot(root, nxJsonConfiguration), folder);
        const uniqueRequirements = Array.dedupeWith(requirements, (left, right) => left.package === right.package && left.url === right.url && SemVer.equals(left.from, right.from));
        const tagCache = yield* Cache.make({
            capacity: Number.POSITIVE_INFINITY,
            lookup: Effect.fnUntraced(
                function* (url: string) {
                    const bare = yield* fs.makeTempDirectoryScoped();
                    yield* runProcess(['git', 'init', '--quiet', '--bare', bare], { cwd: root });
                    yield* runProcess(['git', '-C', bare, 'fetch', '--quiet', '--depth=1', '--filter=tree:0', '--no-tags', url, 'refs/tags/*:refs/tags/*'], { cwd: root });
                    const { stdout } = yield* runProcess(['git', '-C', bare, 'for-each-ref', '--format=%(refname:strip=2)%09%(creatordate:iso-strict)', 'refs/tags'], { cwd: root });
                    return Array.filterMap(stdout.matchAll(/^(?<tag>v?(?<version>\S+))\t(?<published>\S+)$/gmv), ({ groups }) => decodeTag(groups));
                },
                lookups.withPermit,
                Effect.scoped,
            ),
        });
        const graphCache = yield* Cache.make({
            capacity: Number.POSITIVE_INFINITY,
            lookup: Effect.fnUntraced(function* (folder: string) {
                const work = yield* fs.makeTempDirectoryScoped();
                const graph = yield* runDeveloperTool(['swift', 'package', '--package-path', folder, '--scratch-path', scratch(folder), '--enable-all-traits', 'show-dependencies', '--format', 'json'], { cwd: root }).pipe(
                    lookups.withPermit,
                    Effect.flatMap(({ stdout }) => decodeGraph(stdout)),
                );
                const remotes = ({ identity, path }: Node) => lookups.withPermit(SwiftPackage.remoteDependencies(path, { cwd: root, scratch: join(work, identity) }));
                const [ownRemotes, dependents] = yield* Effect.all(
                    [
                        remotes(graph),
                        Effect.forEach(
                            Array.dedupeWith(graph.dependencies.flatMap(descendants), (left, right) => left.identity === right.identity),
                            (node) =>
                                Effect.map(remotes(node), (dependencies) =>
                                    dependencies.flatMap(({ identity, requirement: { range, exact } }) => [...range, ...exact.map((version) => ({ lowerBound: version, upperBound: version }))].map((bound) => ({ ...bound, identity, dependent: `${node.identity} ${node.version}` }))),
                                ),
                            { concurrency: 'unbounded' },
                        ),
                    ],
                    { concurrency: 'unbounded' },
                );
                const bounds = Array.groupBy(dependents.flat(), Struct.get('identity'));
                return new Map(ownRemotes.flatMap(({ identity, location: { remote } }) => remote.map(({ urlString }) => [urlString, bounds[identity] ?? []] as const)));
            }, Effect.scoped),
        });
        const plans = yield* Effect.forEach(
            uniqueRequirements,
            Effect.fnUntraced(function* ({ package: folder, url, from }) {
                const [tags, graph] = yield* Effect.all([Cache.get(tagCache, url), Cache.get(graphCache, folder)], { concurrency: 'unbounded' });
                const bounds = graph.get(url) ?? [];
                const file = join(root, folder, 'Package.swift');
                const currentVersion = SemVer.format(from);
                const fitting = newestRelease(
                    tags.filter(({ version }) => !SemVer.isGreaterThan(version, from) || bounds.every(admits(version))),
                    from,
                );
                const limitation = Option.flatMap(newestRelease(tags, from), ({ tag, version }) =>
                    Option.map(
                        Option.liftPredicate(bounds.filter(version.pipe(admits, Predicate.not)), Array.isReadonlyArrayNonEmpty),
                        (caps) => `tag ${tag} is excluded by ${caps.map(({ dependent, lowerBound, upperBound }) => `${dependent} states ${SemVer.equals(lowerBound, upperBound) ? SemVer.format(lowerBound) : `${SemVer.format(lowerBound)}..<${SemVer.format(upperBound)}`}`).join(', ')}`,
                    ),
                );
                return {
                    move: Option.map(fitting, (head) => ({ ...head, file, url, from: currentVersion, to: SemVer.format(head.version) })),
                    report: Option.match(fitting, {
                        onNone: () => Option.map(limitation, (why) => `${url} ${currentVersion} held in ${file}: ${why}`),
                        onSome: ({ tag, version, published }) => Option.some([`${url} ${currentVersion} -> ${SemVer.format(version)} (tag ${tag}, published ${DateTime.formatIso(published)}) in ${file}`, ...Option.toArray(limitation)].join('; ')),
                    }),
                };
            }),
            { concurrency: 'unbounded' },
        );
        const moves = Array.getSomes(plans.map(Struct.get('move')));
        const sources = yield* Effect.forEach(Record.toEntries(Array.groupBy(moves, Struct.get('file'))), ([file, fileMoves]) => Effect.map(fs.readFileString(file), (text) => ({ file, text, fileMoves })));
        yield* Effect.validate(
            sources.flatMap(({ text, fileMoves }) => fileMoves.filter((move) => !boundOf(move).test(text))),
            ({ file, url, from }) => new Cause.UnknownError(url, `${file} states no "${from}" lower bound inside the .package call naming "${url}"`),
            { discard: true },
        );
        yield* Effect.forEach(Array.getSomes(plans.map(Struct.get('report'))), (line) => Console.log(line), { discard: true });
        yield* Effect.forEach(
            dryRun ? [] : sources,
            ({ file, text, fileMoves }) =>
                fs.writeFileString(
                    file,
                    Array.reduce(fileMoves, text, (content, move) => content.replace(boundOf(move), Formatter.formatJson(move.to))),
                ),
            { discard: true },
        );
        yield* Effect.forEach(packages, (folder) => runDeveloperTool(['swift', 'package', '--package-path', folder, '--scratch-path', scratch(folder), '--enable-all-traits', 'update', ...(dryRun ? ['--dry-run'] : [])], shell), { discard: true });
        yield* Effect.forEach(
            containers,
            Effect.fnUntraced(function* ({ lock, packageLock, resolve }) {
                const lockPath = join(root, lock);
                const existingLocks = yield* Effect.filter(Array.fromNullishOr(packageLock), (path) => fs.exists(join(root, path)));
                yield* dryRun
                    ? Effect.forEach(Array.fromNullishOr(packageLock), (path) => Console.log(`would link: ${lock} -> ${relative(dirname(lock), path)}`), { discard: true }).pipe(Effect.andThen(Console.log(`would run: ${CommandLine.display(resolve)}`)))
                    : fs
                          .remove(lockPath, { force: true })
                          .pipe(Effect.andThen(Effect.forEach(existingLocks, (path) => fs.makeDirectory(dirname(lockPath), { recursive: true }).pipe(Effect.andThen(fs.symlink(relative(dirname(lock), path), lockPath))), { discard: true })), Effect.andThen(runDeveloperTool(resolve, shell)));
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeExecutor };
