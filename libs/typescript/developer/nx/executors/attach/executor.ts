import { createHash } from 'node:crypto';
import { basename, join } from 'node:path';
import { pipeThroughDuplex } from '@effect/platform-node/NodeStream';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, Effect, FileSystem, Function, Option, Record, Result, Schema, Stream, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { executor } from '#/executor';
import { Release } from '#/release';

// --- [MODELS] --------------------------------------------------------------------------

const Asset = Schema.Struct({ name: Schema.String, digest: Schema.NullOr(Schema.String) });
const Page = Schema.Struct({ releaseAssets: Schema.Struct({ nodes: Schema.Array(Asset) }) });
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
        const released = yield* Release.tag(context);
        if (!dryRun && Option.isNone(released)) {
            yield* Cause.done(`skipped ${project.name}: no tag at HEAD`);
        }
        const [fs, packed] = yield* Effect.all([FileSystem.FileSystem, files]);
        const tag = Option.match(released, { onNone: () => '<tag>', onSome: Struct.get('tag') });
        const upload = (items: readonly string[]) => ['gh', 'release', 'upload', tag, ...items, ...__unparsed__] as const;
        const create = ['gh', 'release', 'create', tag, '--verify-tag', ...packed, ...__unparsed__] as const;
        if (dryRun) {
            yield* Cause.done(`would run: ${CommandLine.display(upload(packed))}\nwould run with no release of the tag: ${CommandLine.display(create)}`);
        }
        const query = 'query($owner: String!, $name: String!, $tag: String!, $endCursor: String) { repository(owner:$owner, name:$name) { release(tagName:$tag) { releaseAssets(first:100, after:$endCursor) { nodes { name digest } pageInfo { hasNextPage endCursor } } } } }';
        const { stdout } = yield* run(['gh', 'api', 'graphql', '--paginate', '--slurp', '-F', 'owner={owner}', '-F', 'name={repo}', '-f', `tag=${tag}`, '-f', `query=${query}`], { cwd: root });
        const pages = yield* Schema.decodeEffect(PublishedRelease)(stdout);
        const assets = Record.fromEntries(pages.flatMap(({ data }) => data.repository.release?.releaseAssets.nodes ?? []).map(({ name, digest }) => [name, digest] as const));
        const [present, missing] = Array.partition(packed, (file) => Result.liftPredicate(file, (held) => Record.has(assets, basename(held)), Function.identity));
        const digests = Record.fromEntries(
            yield* Effect.forEach(present, (file) =>
                fs.stream(join(root, file)).pipe(
                    pipeThroughDuplex({ evaluate: () => createHash('sha256') }),
                    Stream.mkUint8Array,
                    Effect.map((digest) => [basename(file), `sha256:${digest.toHex()}`] as const),
                ),
            ),
        );
        yield* Schema.decodeUnknownEffect(Schema.Struct(Record.map(digests, (local) => Schema.Literal(local))), { errors: 'all' })(assets);
        yield* Effect.forEach(Record.keys(digests), (name) => Console.log(`skipped ${name} on ${tag}: digest matches`), { discard: true });
        return yield* Option.match(Option.fromNullishOr(pages[0].data.repository.release), {
            onNone: () => run(create, { cwd: root }),
            onSome: () => (Array.isReadonlyArrayNonEmpty(missing) ? run(upload(missing), { cwd: root }) : Effect.void),
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { attach };
