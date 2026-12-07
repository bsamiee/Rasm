import { hash } from 'node:crypto';
import { basename, join } from 'node:path';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, Effect, FileSystem, Option, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { executor } from '#/executor';
import { releaseTag } from '#/release-tag';

// --- [MODELS] --------------------------------------------------------------------------

const JsonString = Schema.fromJsonString(Schema.String);
class ReleaseAsset extends Schema.Opaque<ReleaseAsset>()(Schema.Struct({ name: Schema.String, digest: Schema.NullOr(Schema.String) })) {}
const ReleaseResponse = Schema.fromJsonString(
    Schema.Struct({
        data: Schema.Struct({
            repository: Schema.NullOr(Schema.Struct({ release: Schema.NullOr(Schema.Struct({ tagName: Schema.String, releaseAssets: Schema.Struct({ nodes: Schema.Array(ReleaseAsset) }) })) })),
        }),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const checkAssetDigest = Effect.fnUntraced(function* (cwd: string, tag: string, assets: ReadonlyMap<string, string | null>, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const name = basename(file);
    const remote = assets.get(name);
    return remote === undefined
        ? { kind: 'upload' as const, file, name, detail: '' }
        : yield* Effect.map(fs.readFile(join(cwd, file)), (bytes) => {
              const local = `sha256:${hash('sha256', bytes)}`;
              return remote === local ? { kind: 'skip' as const, file, name, detail: '' } : { kind: 'conflict' as const, file, name, detail: `${name} on ${tag} holds ${remote ?? 'no digest'}, local is ${local}` };
          });
});

const uploadMissingAssets = Effect.fnUntraced(function* (cwd: string, tag: string, packed: readonly string[], nodes: readonly ReleaseAsset[], upload: (items: readonly string[]) => Array.NonEmptyReadonlyArray<string>) {
    const assets = new Map(nodes.map((asset) => [asset.name, asset.digest] as const));
    const checks = yield* Effect.forEach(packed, (file) => checkAssetDigest(cwd, tag, assets, file), { concurrency: 'unbounded' });
    const { conflict = [], skip = [], upload: missing = [] } = Array.groupBy(checks, Struct.get('kind'));
    yield* Array.match(conflict, {
        onEmpty: () => Effect.void,
        onNonEmpty: (rows) => Effect.fail(new Cause.IllegalArgumentError(`Release asset digest mismatch: ${rows.map(Struct.get('detail')).join('; ')}`)),
    });
    yield* Effect.forEach(skip, ({ name }) => Console.log(`skipped ${name} on ${tag}: digest matches`), { discard: true });
    yield* Array.match(missing, {
        onEmpty: () => Effect.void,
        onNonEmpty: (rows) => run(upload(rows.map(Struct.get('file'))), { cwd }),
    });
});

const publishReleaseAssets = Effect.fnUntraced(function* (cwd: string, tag: string, packed: readonly string[], upload: (items: readonly string[]) => Array.NonEmptyReadonlyArray<string>, create: Array.NonEmptyReadonlyArray<string>) {
    const encodedTag = yield* Schema.encodeEffect(JsonString)(tag);
    const query = `{ repository(owner: "{owner}", name: "{repo}") { release(tagName: ${encodedTag}) { tagName releaseAssets(first: 100) { nodes { name digest } } } } }`;
    const { stdout } = yield* run(['gh', 'api', 'graphql', '-F', `query=${query}`], { cwd });
    const { data } = yield* Schema.decodeEffect(ReleaseResponse)(stdout);
    return yield* Option.match(Option.fromNullishOr(data.repository?.release), {
        onNone: () => run(create, { cwd }),
        onSome: (release) => uploadMissingAssets(cwd, tag, packed, release.releaseAssets.nodes, upload),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const attach = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Previews upload and release creation without requiring a tag or running gh, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Uploads release files to the GitHub release of the project tag at HEAD, skipping matching digests, failing on differing digests, creating a missing release, and skipping without a tag',
    }),
    function* ({ dryRun, __unparsed__: words }, context) {
        const { files, project, root: cwd } = context;
        const released = yield* releaseTag(context);
        yield* !dryRun && Option.isNone(released) ? Cause.done(`skipped ${project.name}: no tag at HEAD`) : Effect.void;
        const packed = yield* files;
        const tag = Option.match(released, { onNone: () => '<tag>', onSome: Struct.get('tag') });
        const upload = (items: readonly string[]): Array.NonEmptyReadonlyArray<string> => ['gh', 'release', 'upload', tag, ...items, ...words];
        const create: Array.NonEmptyReadonlyArray<string> = ['gh', 'release', 'create', tag, '--verify-tag', ...packed, ...words];
        return yield* dryRun ? Console.log(`would run: ${CommandLine.display(upload(packed))}\nwould run with no release of the tag: ${CommandLine.display(create)}`) : publishReleaseAssets(cwd, tag, packed, upload, create);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { attach };
