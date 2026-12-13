import { createHash } from 'node:crypto';
import { basename, join } from 'node:path';
import { pipeThroughDuplex } from '@effect/platform-node/NodeStream';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Console, Effect, FileSystem, Function, Option, Record, Result, Schema, Stream } from 'effect';
import { CommandLine } from 'effect/process';
import { executor } from '#/executor';
import { Release } from '#/release';

// --- [MODELS] --------------------------------------------------------------------------

const Asset = Schema.Struct({ name: Schema.String, digest: Schema.NullOr(Schema.String) });
const Page = Schema.Struct({ isDraft: Schema.Boolean, releaseAssets: Schema.Struct({ nodes: Schema.Array(Asset) }) });
const PublishedRelease = Schema.Struct({ data: Schema.Struct({ repository: Schema.Struct({ release: Schema.NullOr(Page) }) }) }).pipe(Schema.NonEmptyArray, Schema.fromJsonString);

// --- [COMPOSITION] ---------------------------------------------------------------------

const attach = executor(
    Schema.Struct({
        dryRun: executor.dryRun.annotate({ description: 'Previews upload and release creation without requiring a tag or running gh, default from NX_DRY_RUN' }),
    }).annotate({
        description: 'Uploads release files to the GitHub release of the project tag at HEAD, skipping matching digests, failing on differing digests, creating a missing release, and skipping without a tag',
    }),
    function* ({ dryRun, __unparsed__ }, context) {
        const { files, project, root } = context;
        const [released, checksums] = yield* Effect.all([Release.tag(context), Config.option(Config.NonEmptyString('RELEASE_CHECKSUMS'))]);
        const tag = yield* Option.match(released, {
            onNone: () =>
                dryRun
                    ? Effect.succeed('<tag>')
                    : Option.match(checksums, {
                          onSome: () => Effect.fail(new Cause.NoSuchElementError(`Missing release tag for ${project.name}`)),
                          onNone: () => Cause.done(`skipped ${project.name}: no tag at HEAD`),
                      }),
            onSome: (head) => Effect.succeed(head.tag),
        });
        const [fs, packed] = yield* Effect.all([FileSystem.FileSystem, files]);
        const upload = (items: readonly string[]) => ['gh', 'release', 'upload', tag, ...items, ...__unparsed__] as const;
        const create = ['gh', 'release', 'create', tag, '--verify-tag', ...packed, ...__unparsed__] as const;
        yield* dryRun ? Cause.done(`would run: ${CommandLine.display(upload(packed))}\nwould run with no release of the tag: ${CommandLine.display(create)}`) : Effect.void;
        const query = 'query($owner: String!, $name: String!, $tag: String!, $endCursor: String) { repository(owner:$owner, name:$name) { release(tagName:$tag) { isDraft releaseAssets(first:100, after:$endCursor) { nodes { name digest } pageInfo { hasNextPage endCursor } } } } }';
        const { stdout } = yield* run(['gh', 'api', 'graphql', '--paginate', '--slurp', '-F', 'owner={owner}', '-F', 'name={repo}', '-f', `tag=${tag}`, '-f', `query=${query}`], { cwd: root });
        const pages = yield* Schema.decodeEffect(PublishedRelease)(stdout);
        const { release } = pages[0].data.repository;
        yield* Option.isSome(checksums) && release?.isDraft !== true ? Effect.fail(new Cause.NoSuchElementError(`Expected a draft release for ${tag}`)) : Effect.void;
        const assets = Record.fromEntries(pages.flatMap(({ data }) => data.repository.release?.releaseAssets.nodes ?? []).map(({ name, digest }) => [name, digest] as const));
        const [matched, missing] = Array.partition(packed, (file) => Result.liftPredicate(file, (held) => Record.has(assets, basename(held)), Function.identity));
        const digests = Record.fromEntries(
            yield* Effect.forEach(Option.isSome(checksums) ? packed : matched, (file) =>
                fs.stream(join(root, file)).pipe(
                    pipeThroughDuplex({ evaluate: () => createHash('sha256') }),
                    Stream.mkUint8Array,
                    Effect.map((digest) => [basename(file), digest.toHex()] as const),
                ),
            ),
        );
        const present = Record.filter(digests, (_, name) => Record.has(assets, name));
        yield* Schema.decodeUnknownEffect(Schema.Struct(Record.map(present, (local) => Schema.Literal(`sha256:${local}`))), { errors: 'all' })(assets);
        yield* Effect.forEach(Record.keys(present), (name) => Console.log(`skipped ${name} on ${tag}: digest matches`), { discard: true });
        yield* Option.match(Option.fromNullishOr(release), {
            onNone: () => run(create, { cwd: root }),
            onSome: () => (Array.isReadonlyArrayNonEmpty(missing) ? run(upload(missing), { cwd: root }) : Effect.void),
        });
        yield* Option.match(checksums, {
            onNone: () => Effect.void,
            onSome: (path) =>
                fs.writeFileString(
                    path,
                    Record.toEntries(digests)
                        .map(([name, digest]) => `${digest}  ${tag}/${name}\n`)
                        .join(''),
                    { flag: 'a' },
                ),
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { attach };
