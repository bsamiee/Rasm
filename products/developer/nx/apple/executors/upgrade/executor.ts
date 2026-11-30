import { Dry, newest } from '@rasm/nx/release';
import { dried, executor, spawned } from '@rasm/nx/runtime';
import { Array, Cause, DateTime, Effect, FileSystem, Option, Path, Result, Schema, SemVer, Struct } from 'effect';
import { commands } from '#/executors/run/executor';
import { MANIFEST } from '#/swift-package';

// --- [MODELS] --------------------------------------------------------------------------

const Upgrade = Schema.Struct({
    ...Dry.fields,
    package: Schema.String.annotate({ description: 'Package folder the plugin infers, passed as --package-path' }),
}).annotate({
    title: 'Upgrade',
    description:
        "Moves the lower bound of each remote requirement of Package.swift whose range ends at the next major, the range from: states, to the highest semver tag git ls-remote lists for its repository, a prerelease tag counting where it names no commit build and was published at or after the bound's own tag, as SwiftPM admits a prerelease only into a range with a prerelease bound, then moves Package.resolved with swift package update",
});
const Dumped = Schema.fromJsonString(
    Schema.Struct({
        dependencies: Schema.Array(
            Schema.Struct({
                sourceControl: Schema.Array(
                    Schema.Struct({
                        location: Schema.Struct({ remote: Schema.Array(Schema.Struct({ urlString: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
                        requirement: Schema.Struct({ range: Schema.Array(Schema.Struct({ lowerBound: Schema.SemVerFromString, upperBound: Schema.SemVerFromString })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
                    }),
                ).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            }),
        ),
    }),
);
const Published = Schema.Array(Schema.Tuple([Schema.String, Schema.DateTimeUtcFromString]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const dated = Effect.fnUntraced(function* (url: string, tags: Array.NonEmptyReadonlyArray<string>, cwd: string) {
    const bare = yield* (yield* FileSystem.FileSystem).makeTempDirectoryScoped();
    yield* spawned(['git', 'init', '--quiet', '--bare', bare], { cwd });
    yield* spawned(['git', '-C', bare, 'fetch', '--quiet', '--depth=1', '--filter=tree:0', '--no-tags', url, ...tags.map((tag) => `refs/tags/${tag}:refs/tags/${tag}`)], { cwd });
    const listed = yield* spawned(['git', '-C', bare, 'for-each-ref', '--format=%(refname:strip=2)%09%(creatordate:iso-strict)', 'refs/tags'], { cwd });
    return new Map(yield* Schema.decodeUnknownEffect(Published)(Array.map(listed.trim().split('\n'), (line) => line.split('\t'))));
}, Effect.scoped);

const upgraded = Effect.fnUntraced(function* (requirement: { readonly url: string; readonly lowerBound: SemVer.SemVer; readonly upperBound: SemVer.SemVer }, cwd: string) {
    const { url, lowerBound } = requirement;
    const listed = yield* spawned(['git', 'ls-remote', '--tags', '--refs', url], { cwd });
    const tags = Array.filterMap(listed.matchAll(/refs\/tags\/(?<tag>\S+)$/gmu), ([, tag = '']) => Result.map(SemVer.parse(tag.replace(/^v/u, '')), (version) => ({ tag, version })));
    const current = tags.filter(({ version }) => SemVer.equals(version, lowerBound));
    const later = tags.filter(({ version }) => SemVer.isGreaterThan(version, lowerBound));
    const published = yield* Array.isReadonlyArrayNonEmpty(later) ? dated(url, Array.map(Array.appendAll(later, current), Struct.get('tag')), cwd) : Effect.succeed(new Map<string, DateTime.Utc>());
    const dates = [...later, ...current].flatMap((held) => Array.fromNullishOr(published.get(held.tag)).map((at) => ({ ...held, published: at })));
    return Option.map(newest(lowerBound, dates), (head) => ({ ...requirement, head }));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Upgrade, function* ({ package: root, dryRun }, context) {
    const [fs, path, dry] = yield* Effect.all([FileSystem.FileSystem, Path.Path, dried(dryRun)]);
    const file = path.join(context.root, root, MANIFEST);
    const { dependencies } = yield* Effect.flatMap(spawned(['swift', 'package', '--package-path', root, 'dump-package'], { cwd: context.root }), Schema.decodeEffect(Dumped));
    const requirements = dependencies
        .flatMap(Struct.get('sourceControl'))
        .flatMap(({ location, requirement }) => Array.cartesianWith(location.remote, requirement.range, ({ urlString }, range) => ({ url: urlString, ...range })))
        .filter(({ lowerBound, upperBound }) => SemVer.equals(upperBound, lowerBound.pipe(SemVer.release, SemVer.bumpMajor)));
    const moves = Array.getSomes(yield* Effect.forEach(requirements, (requirement) => upgraded(requirement, context.root), { concurrency: 'unbounded' }));
    const source = yield* fs.readFileString(file);
    const rewritten = yield* Effect.reduce(
        moves,
        () => source,
        (text, { url, lowerBound, head }) => {
            const bound = new RegExp(`(?<call>${RegExp.escape(JSON.stringify(url))}[^)]*?)${RegExp.escape(JSON.stringify(SemVer.format(lowerBound)))}`, 'u');
            return bound.test(text) ? Effect.succeed(text.replace(bound, (_, call: string) => `${call}${JSON.stringify(SemVer.format(head.version))}`)) : new Cause.UnknownError(url, `${file} states no "${SemVer.format(lowerBound)}" lower bound inside the .package call naming "${url}"`);
        },
    );
    yield* Effect.forEach(moves, ({ url, lowerBound, head }) => Effect.logInfo(`${url} ${SemVer.format(lowerBound)} -> ${SemVer.format(head.version)} (tag ${head.tag}, published ${DateTime.formatIso(head.published)}) in ${file}`), { discard: true });
    yield* dry || moves.length === 0 ? Effect.void : fs.writeFileString(file, rewritten);
    return yield* commands({ runs: [['swift', 'package', '--package-path', root, 'update', ...(dry ? ['--dry-run'] : [])]] }, context.root);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Upgrade };
