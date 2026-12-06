import { hash } from 'node:crypto';
import { basename, join } from 'node:path';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, Effect, FileSystem, Option, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { executor } from '#/executor';
import { releaseTag } from '#/release-tag';

// --- [MODELS] --------------------------------------------------------------------------

const ReleaseResponse = Schema.fromJsonString(
    Schema.Struct({
        data: Schema.Struct({
            repository: Schema.NullOr(
                Schema.Struct({
                    release: Schema.NullOr(
                        Schema.Struct({
                            tagName: Schema.String,
                            releaseAssets: Schema.Struct({
                                nodes: Schema.Array(Schema.Struct({ name: Schema.String, digest: Schema.NullOr(Schema.String) })),
                            }),
                        }),
                    ),
                }),
            ),
        }),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Previews upload and release creation without requiring a tag or running gh, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Uploads release files to the GitHub release of the project tag at HEAD, skipping matching digests, failing on differing digests, creating a missing release, and skipping without a tag',
    }),
    function* ({ dryRun, __unparsed__: words }, context) {
        const { files, project, root: cwd } = context;
        const released = yield* releaseTag(context);
        if (!dryRun && Option.isNone(released)) {
            return yield* Cause.done(`skipped ${project.name}: no tag at HEAD`);
        }
        const packed = yield* files;
        const tag = Option.match(released, { onNone: () => '<tag>', onSome: Struct.get('tag') });
        const upload = (items: readonly string[]) => ['gh', 'release', 'upload', tag, ...items, ...words] as const;
        const create = ['gh', 'release', 'create', tag, '--verify-tag', ...packed, ...words] as const;
        if (dryRun) {
            return yield* Console.log(`would run: ${CommandLine.display(upload(packed))}\nwould run with no release of the tag: ${CommandLine.display(create)}`);
        }
        const query = `{ repository(owner: "{owner}", name: "{repo}") { release(tagName: ${JSON.stringify(tag)}) { tagName releaseAssets(first: 100) { nodes { name digest } } } } }`;
        const { stdout } = yield* run(['gh', 'api', 'graphql', '-F', `query=${query}`], { cwd });
        const { data } = yield* Schema.decodeEffect(ReleaseResponse)(stdout);
        const release = data.repository?.release ?? null;
        if (release === null) {
            return yield* run(create, { cwd });
        }
        const fs = yield* FileSystem.FileSystem;
        const assets = new Map(release.releaseAssets.nodes.map((asset) => [asset.name, asset.digest] as const));
        const checks = yield* Effect.forEach(
            packed,
            Effect.fnUntraced(function* (file) {
                const name = basename(file);
                const remote = assets.get(name);
                if (remote === undefined) {
                    return { kind: 'upload' as const, file, name, detail: '' };
                }
                const local = `sha256:${hash('sha256', yield* fs.readFile(join(cwd, file)))}`;
                return remote === local ? { kind: 'skip' as const, file, name, detail: '' } : { kind: 'conflict' as const, file, name, detail: `${name} on ${tag} holds ${remote ?? 'no digest'}, local is ${local}` };
            }),
            { concurrency: 'unbounded' },
        );
        const { conflict = [], skip = [], upload: missing = [] } = Array.groupBy(checks, Struct.get('kind'));
        if (conflict.length > 0) {
            return yield* new Cause.IllegalArgumentError(`Release asset digest mismatch: ${conflict.map(Struct.get('detail')).join('; ')}`);
        }
        yield* Effect.forEach(skip, ({ name }) => Console.log(`skipped ${name} on ${tag}: digest matches`), { discard: true });
        if (missing.length > 0) {
            yield* run(upload(missing.map(Struct.get('file'))), { cwd });
        }
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
