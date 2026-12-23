import { hash } from 'node:crypto';
import { basename, join } from 'node:path';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, Effect, FileSystem, Function, Option, Record, Result, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { executor } from '#/executor';
import { Release } from '#/release';

// --- [TYPES] ---------------------------------------------------------------------------

const Asset = Schema.Struct({ name: Schema.String, digest: Schema.NullOr(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePublishedRelease = Schema.Struct({ data: Schema.Struct({ repository: Schema.Struct({ release: Schema.NullOr(Schema.Struct({ releaseAssets: Schema.Struct({ nodes: Schema.Array(Asset) }) })) }) }) }).pipe(Schema.NonEmptyArray, Schema.fromJsonString, Schema.decodeEffect);

// --- [COMPOSITION] ---------------------------------------------------------------------

const attach = executor(
    Schema.Struct({ dryRun: executor.dryRun.annotate({ description: 'Previews upload and release creation without requiring a tag or running gh, default from NX_DRY_RUN' }) }).annotate({
        description: 'Uploads release files to the GitHub release of the project tag at HEAD, skipping matching digests, failing on differing digests, creating a missing release, and skipping without a tag',
    }),
    function* ({ dryRun, __unparsed__ }, context) {
        const { files, project, root } = context;
        const tag = yield* Option.match(yield* Release.tag(context), { onNone: () => (dryRun ? Effect.succeed('<tag>') : Cause.done(`skipped ${project.name}: no tag at HEAD`)), onSome: (head) => Effect.succeed(head.tag) });
        const [fs, packed] = yield* Effect.all([FileSystem.FileSystem, files]);
        const upload = (items: readonly string[]) => ['gh', 'release', 'upload', tag, ...items, ...__unparsed__] as const;
        const create = ['gh', 'release', 'create', tag, '--verify-tag', ...packed, ...__unparsed__] as const;
        yield* dryRun ? Cause.done(`would run: ${CommandLine.display(upload(packed))}\nwould run with no release of the tag: ${CommandLine.display(create)}`) : Effect.void;
        const query = `query($owner: String!, $name: String!, $tag: String!, $endCursor: String) { repository(owner:$owner, name:$name) { release(tagName:$tag) { releaseAssets(first:100, after:$endCursor) { nodes { ${Record.keys(Asset.fields).join(' ')} } pageInfo { hasNextPage endCursor } } } } }`;
        const pages = yield* run(['gh', 'api', 'graphql', '--paginate', '--slurp', '-F', 'owner={owner}', '-F', 'name={repo}', '-f', `tag=${tag}`, '-f', `query=${query}`], { cwd: root }).pipe(Effect.flatMap(({ stdout }) => decodePublishedRelease(stdout)));
        const assets = Record.fromEntries(pages.flatMap(({ data }) => data.repository.release?.releaseAssets.nodes ?? []).map(({ name, digest }) => [name, digest] as const));
        const [matched, missing] = Array.partition(packed, (file) => Result.liftPredicate(file, (held) => Record.has(assets, basename(held)), Function.identity));
        const digests = Record.fromEntries(yield* Effect.forEach(matched, (file) => Effect.map(fs.readFile(join(root, file)), (bytes) => [basename(file), hash('sha256', bytes, 'hex')] as const)));
        yield* Schema.decodeUnknownEffect(Schema.Struct(Record.map(digests, (local) => Schema.Literal(`sha256:${local}`))), { errors: 'all' })(assets);
        yield* Effect.forEach(Record.keys(digests), (name) => Console.log(`skipped ${name} on ${tag}: digest matches`), { discard: true });
        yield* pages[0].data.repository.release === null ? run(create, { cwd: root }) : Effect.when(run(upload(missing), { cwd: root }), Effect.succeed(Array.isReadonlyArrayNonEmpty(missing)));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { attach };
