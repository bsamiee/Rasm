import { hash } from 'node:crypto';
import { basename, join } from 'node:path';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, Effect, FileSystem, Function, Option, Record, Result, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { executor } from '#/executor';
import { releaseTag } from '#/release-tag';

// --- [MODELS] --------------------------------------------------------------------------

const Release = Schema.fromJsonString(
    Schema.Struct({
        data: Schema.Struct({
            repository: Schema.NullOr(Schema.Struct({ release: Schema.NullOr(Schema.Struct({ releaseAssets: Schema.Struct({ nodes: Schema.Array(Schema.Struct({ name: Schema.String, digest: Schema.NullOr(Schema.String) })) }) })) })),
        }),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const attach = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Previews upload and release creation without requiring a tag or running gh, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Uploads release files to the GitHub release of the project tag at HEAD, skipping matching digests, failing on differing digests, creating a missing release, and skipping without a tag',
    }),
    function* ({ dryRun, __unparsed__ }, context) {
        const { files, project, root } = context;
        const released = yield* releaseTag(context);
        yield* Effect.when(Cause.done(`skipped ${project.name}: no tag at HEAD`), Effect.succeed(!dryRun && Option.isNone(released)));
        const [fs, packed] = yield* Effect.all([FileSystem.FileSystem, files]);
        const tag = Option.match(released, { onNone: () => '<tag>', onSome: Struct.get('tag') });
        const upload = (items: readonly string[]) => ['gh', 'release', 'upload', tag, ...items, ...__unparsed__] as const;
        const create = ['gh', 'release', 'create', tag, '--verify-tag', ...packed, ...__unparsed__] as const;
        yield* Effect.when(Cause.done(`would run: ${CommandLine.display(upload(packed))}\nwould run with no release of the tag: ${CommandLine.display(create)}`), Effect.succeed(dryRun));
        const { stdout } = yield* run(
            ['gh', 'api', 'graphql', '-F', 'owner={owner}', '-F', 'name={repo}', '-f', `tag=${tag}`, '-f', 'query=query($owner: String!, $name: String!, $tag: String!) { repository(owner: $owner, name: $name) { release(tagName: $tag) { releaseAssets(first: 100) { nodes { name digest } } } } }'],
            { cwd: root },
        );
        const { data } = yield* Schema.decodeEffect(Release)(stdout);
        const release = Option.fromNullishOr(data.repository?.release);
        const assets = Record.fromEntries(Option.toArray(release).flatMap(({ releaseAssets }) => releaseAssets.nodes.map(({ name, digest }) => [name, digest] as const)));
        const [present, missing] = Array.partition(packed, (file) => Result.liftPredicate(file, (held) => Record.has(assets, basename(held)), Function.identity));
        const digests = Record.fromEntries(yield* Effect.forEach(present, (file) => Effect.map(fs.readFile(join(root, file)), (bytes) => [basename(file), `sha256:${hash('sha256', bytes)}`] as const), { concurrency: 'unbounded' }));
        yield* Schema.decodeUnknownEffect(Schema.Struct(Record.map(digests, (local) => Schema.Literal(local))), { errors: 'all' })(assets);
        yield* Effect.forEach(Record.keys(digests), (name) => Console.log(`skipped ${name} on ${tag}: digest matches`), { discard: true });
        return yield* Option.match(release, {
            onNone: () => run(create, { cwd: root }),
            onSome: () => Effect.when(run(upload(missing), { cwd: root }), Effect.succeed(Array.isReadonlyArrayNonEmpty(missing))),
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { attach };
