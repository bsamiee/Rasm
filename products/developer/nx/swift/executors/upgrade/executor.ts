import { dirname, join, relative } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Release } from '@rasm/nx/release';
import { run } from '@rasm/process/child/run';
import { Array, Cache, Cause, Console, DateTime, Effect, FileSystem, Formatter, Iterable, Option, Predicate, Record, Schema, SemVer, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';
import { SwiftPackage } from '#/swift-package';

// --- [VALUES] --------------------------------------------------------------------------

const PACKAGE_CALL = /\.package\s*\(/gv;
const SWIFT_TOKEN = /"(?:\\.|[^"\\])*"|\/\/[^\n]*|\/\*[\s\S]*?\*\/|[\(\)]/gv;
const PAREN_DELTA: Record.ReadonlyRecord<string, number> = { '(': 1, ')': -1 };

// --- [TYPES] ---------------------------------------------------------------------------

const decodeTag = Schema.decodeUnknownResult(Schema.Struct({ tag: Schema.String, version: Schema.SemVerFromString, published: Schema.DateTimeUtcFromString }));

const Requirement = Schema.Struct({ package: Schema.String, url: Schema.String, from: Schema.SemVerFromString });

const Bound = Schema.Struct({ lowerBound: Schema.SemVerFromString, upperBound: Schema.SemVerFromString });

const decodeManifest = Schema.decodeEffect(
    Schema.Struct({
        dependencies: Schema.Array(
            Schema.Struct({
                sourceControl: Schema.Struct({
                    identity: Schema.String,
                    location: Schema.Struct({ remote: Schema.Struct({ urlString: Schema.String }).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
                    requirement: Schema.Struct({ range: Bound.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))), exact: Schema.SemVerFromString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
                }).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
            }),
        ),
    }).pipe(Schema.fromJsonString),
);

interface Node {
    readonly identity: string;
    readonly version: string;
    readonly path: string;
    readonly dependencies: readonly Node[];
}
const Node: Schema.Codec<Node> = Schema.Struct({ identity: Schema.String, version: Schema.String, path: Schema.String, dependencies: Schema.Array(Schema.suspend((): Schema.Codec<Node> => Node)) });
const decodeGraph = Schema.decodeEffect(Schema.fromJsonString(Node));

const ContainerUpgrade = Schema.Struct({ lock: Schema.String, seed: Schema.optionalKey(Schema.String), resolve: Schema.NonEmptyArray(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const descendants = (node: Node): readonly Node[] => [node, ...node.dependencies.flatMap(descendants)];

const findBound = (text: string, url: string, stated: string): Option.Option<{ readonly start: number; readonly end: number }> => {
    const urlToken = Formatter.formatJson(url);
    const boundToken = Formatter.formatJson(stated);
    return Option.fromUndefinedOr(
        Iterator.from(text.matchAll(PACKAGE_CALL))
            .map((call) => {
                const bodyStart = call.index + call[0].length;
                const body = text.slice(bodyStart);
                return Iterator.from(
                    Iterable.scan(body.matchAll(SWIFT_TOKEN), { depth: 1, seenUrl: false, found: Option.none<{ readonly start: number; readonly end: number }>() }, ({ depth, seenUrl, found }, { 0: token, index }) => ({
                        depth: depth + (PAREN_DELTA[token] ?? 0),
                        seenUrl: seenUrl || token === urlToken,
                        found: Option.orElse(found, () => (seenUrl && token === boundToken ? Option.some({ start: bodyStart + index, end: bodyStart + index + token.length }) : Option.none())),
                    })),
                ).find(({ depth, found }) => depth === 0 || Option.isSome(found))?.found;
            })
            .find((candidate): candidate is Option.Some<{ readonly start: number; readonly end: number }> => candidate !== undefined && Option.isSome(candidate))?.value,
    );
};

const admits =
    (version: SemVer.SemVer) =>
    ({ lowerBound, upperBound }: typeof Bound.Type): boolean =>
        (!SemVer.isPrerelease(version) || ((SemVer.isPrerelease(lowerBound) || SemVer.isPrerelease(upperBound)) && (SemVer.isPrerelease(upperBound) || !version.pipe(SemVer.release, SemVer.equals(upperBound))))) &&
        (SemVer.equals(version, lowerBound) || (SemVer.isGreaterThanOrEqualTo(version, lowerBound) && SemVer.isLessThan(version, upperBound)));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        packages: executor.defaulted(Schema.Array(Schema.String), [], 'Package folders, each passed as --package-path'),
        requirements: executor.defaulted(Schema.Array(Requirement), [], 'Remote requirements with a range up to the next major or minor'),
        containers: executor.defaulted(Schema.Array(ContainerUpgrade), [], 'Xcode containers whose Package.resolved files are relinked and resolved after SwiftPM updates'),
    }).annotate({
        description:
            'Moves each remote requirement of Package.swift with a range up to the next major or minor to the highest semver tag of its repository inside the ranges every other package of the resolved graph states for it, holding and reporting a requirement whose newer tags a dependent excludes, updates Package.resolved via swift package update, and resolves Xcode container package dependencies',
    }),
    function* ({ packages, requirements, containers, dryRun }, { root }) {
        const [fs, cacheRoot] = yield* Effect.all([FileSystem.FileSystem, SwiftPackage.cacheRoot]);
        const scratch = SwiftPackage.scratch(cacheRoot);
        const uniqueRequirements = Array.dedupeWith(requirements, (left, right) => left.package === right.package && left.url === right.url && SemVer.equals(left.from, right.from));
        const tagCache = yield* Cache.make({
            capacity: Number.POSITIVE_INFINITY,
            lookup: Effect.fnUntraced(function* (url: string) {
                const bare = yield* fs.makeTempDirectoryScoped();
                yield* run(['git', 'init', '--quiet', '--bare', bare], { cwd: root });
                yield* run(['git', '-C', bare, 'fetch', '--quiet', '--depth=1', '--filter=tree:0', '--no-tags', url, 'refs/tags/*:refs/tags/*'], { cwd: root });
                const { stdout } = yield* run(['git', '-C', bare, 'for-each-ref', '--format=%(refname:strip=2)%09%(creatordate:iso-strict)', 'refs/tags'], { cwd: root });
                return Array.filterMap(stdout.matchAll(/^(?<tag>v?(?<version>\S+))\t(?<published>\S+)$/gmv), ({ groups }) => decodeTag(groups));
            }, Effect.scoped),
        });
        const graphCache = yield* Cache.make({
            capacity: Number.POSITIVE_INFINITY,
            lookup: Effect.fnUntraced(function* (folder: string) {
                const work = yield* fs.makeTempDirectoryScoped();
                const graph = yield* runSanitized(['swift', 'package', '--package-path', folder, '--scratch-path', scratch(folder), 'show-dependencies', '--format', 'json'], { cwd: root }).pipe(Effect.flatMap(({ stdout }) => decodeGraph(stdout)));
                const dump = ({ identity, path }: Node) =>
                    run(['swift', 'package', '--package-path', path, '--scratch-path', join(work, identity), 'dump-package'], { cwd: root }).pipe(
                        Effect.flatMap(({ stdout }) => decodeManifest(stdout)),
                        Effect.map(({ dependencies }) => dependencies.flatMap(Struct.get('sourceControl'))),
                    );
                const [stated, dependents] = yield* Effect.all(
                    [
                        dump(graph),
                        Effect.forEach(
                            Array.dedupeWith(graph.dependencies.flatMap(descendants), (left, right) => left.identity === right.identity),
                            (node) => Effect.map(dump(node), (held) => held.flatMap(({ identity, requirement: { range, exact } }) => [...range, ...exact.map((version) => ({ lowerBound: version, upperBound: version }))].map((bound) => ({ ...bound, identity, dependent: `${node.identity} ${node.version}` })))),
                            { concurrency: 16 },
                        ),
                    ],
                    { concurrency: 'unbounded' },
                );
                const bounds = Array.groupBy(dependents.flat(), Struct.get('identity'));
                return new Map(stated.flatMap(({ identity, location: { remote } }) => remote.map(({ urlString }) => [urlString, bounds[identity] ?? []] as const)));
            }, Effect.scoped),
        });
        const plans = yield* Effect.forEach(
            uniqueRequirements,
            Effect.fnUntraced(function* ({ package: folder, url, from }) {
                const [tags, graph] = yield* Effect.all([Cache.get(tagCache, url), Cache.get(graphCache, folder)], { concurrency: 'unbounded' });
                const bounds = graph.get(url) ?? [];
                const file = join(root, folder, 'Package.swift');
                const stated = SemVer.format(from);
                const fitting = Release.selectNewest(
                    from,
                    tags.filter(({ version }) => !SemVer.isGreaterThan(version, from) || bounds.every(admits(version))),
                );
                const capped = Option.flatMap(Release.selectNewest(from, tags), ({ tag, version }) =>
                    Option.map(
                        Option.liftPredicate(bounds.filter(version.pipe(admits, Predicate.not)), Array.isReadonlyArrayNonEmpty),
                        (caps) => `tag ${tag} is excluded by ${caps.map(({ dependent, lowerBound, upperBound }) => `${dependent} states ${SemVer.equals(lowerBound, upperBound) ? SemVer.format(lowerBound) : `${SemVer.format(lowerBound)}..<${SemVer.format(upperBound)}`}`).join(', ')}`,
                    ),
                );
                return {
                    move: Option.map(fitting, (head) => ({ ...head, file, url, from: stated, to: SemVer.format(head.version) })),
                    report: Option.match(fitting, {
                        onNone: () => Option.map(capped, (why) => `${url} ${stated} held in ${file}: ${why}`),
                        onSome: ({ tag, version, published }) => Option.some([`${url} ${stated} -> ${SemVer.format(version)} (tag ${tag}, published ${DateTime.formatIso(published)}) in ${file}`, ...Option.toArray(capped)].join('; ')),
                    }),
                };
            }),
            { concurrency: 16 },
        );
        const moves = Array.getSomes(plans.map(Struct.get('move')));
        const sources = yield* Effect.forEach(Record.toEntries(Array.groupBy(moves, Struct.get('file'))), ([file, moved]) => Effect.map(fs.readFileString(file), (text) => ({ file, text, moved })));
        yield* Effect.validate(
            sources.flatMap(({ text, moved }) => moved.filter(({ url, from }) => Option.isNone(findBound(text, url, from)))),
            ({ file, url, from }) => new Cause.UnknownError(url, `${file} states no "${from}" lower bound inside the .package call naming "${url}"`),
            { discard: true },
        );
        yield* Effect.forEach(Array.getSomes(plans.map(Struct.get('report'))), (line) => Console.log(line), { discard: true });
        yield* Effect.forEach(
            dryRun ? [] : sources,
            ({ file, text, moved }) =>
                fs.writeFileString(
                    file,
                    moved.reduce((held, { url, from, to }) => Option.match(findBound(held, url, from), { onNone: () => held, onSome: ({ start, end }) => `${held.slice(0, start)}${Formatter.formatJson(to)}${held.slice(end)}` }), text),
                ),
            { discard: true },
        );
        yield* Effect.forEach(packages, (folder) => runSanitized(['swift', 'package', '--package-path', folder, '--scratch-path', scratch(folder), 'update', ...(dryRun ? ['--dry-run'] : [])], { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        yield* Effect.forEach(
            containers,
            Effect.fnUntraced(function* ({ lock, seed, resolve }) {
                const lockPath = join(root, lock);
                const seeded = yield* Effect.filter(Array.fromNullishOr(seed), (held) => fs.exists(join(root, held)));
                yield* dryRun
                    ? Effect.forEach(Array.fromNullishOr(seed), (held) => Console.log(`would link: ${lock} -> ${relative(dirname(lock), held)}`), { discard: true }).pipe(Effect.andThen(Console.log(`would run: ${CommandLine.display(resolve)}`)))
                    : fs
                          .remove(lockPath, { force: true })
                          .pipe(
                              Effect.andThen(Effect.forEach(seeded, (held) => fs.makeDirectory(dirname(lockPath), { recursive: true }).pipe(Effect.andThen(fs.symlink(relative(dirname(lock), held), lockPath))), { discard: true })),
                              Effect.andThen(runSanitized(resolve, { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' })),
                          );
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
