import { join } from 'node:path';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { executor } from '@rasm/nx/executor';
import { releaseTag } from '@rasm/nx/release/tag';
import { Cause, Console, Effect, FileSystem, Option, Pull, Schema } from 'effect';
import { Listing } from '#/listing';
import { Manifest } from '#/manifest';
import { WebStore } from '#/web-store';

// --- [COMPOSITION] ---------------------------------------------------------------------

const publish = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        credential: Schema.String.annotate({ description: 'Environment variable holding the Chrome Web Store OAuth access token', default: WebStore.environment.credential }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(WebStore.environment.credential))),
        publisher: Schema.String.annotate({ description: 'Environment variable holding the Chrome Web Store publisher ID', default: WebStore.environment.publisher }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(WebStore.environment.publisher))),
        deployTarget: Schema.String.annotate({ description: 'Target that creates store.json and its item ID when absent', default: 'deploy' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('deploy'))),
    }).annotate({
        description: 'Uploads packed Chrome extension archives to the Chrome Web Store API after gating on HEAD tag and credentials, then submits them for review',
    }),
    function* ({ dryRun, credential, publisher, deployTarget }, context) {
        const fs = yield* FileSystem.FileSystem;
        const [released, store] = yield* Effect.all([releaseTag(context), WebStore.connect({ credential, publisher })], { concurrency: 'unbounded' });
        const stop = (reason: string) => (dryRun ? Console.log(`dry-run ${context.project.name}: ${reason}`) : Cause.done(`skipped ${context.project.name}: ${reason}`));
        if (Option.isNone(released)) {
            yield* stop('no tag at HEAD');
        }
        if (Option.isNone(store)) {
            yield* stop(`${credential} or ${publisher} not set`);
        }
        const storeFile = join(context.root, context.project.data.root, Listing.file);
        yield* Effect.forEach(
            (yield* context.files).filter(ZipArchive.isFinished).map((file) => join(context.root, file)),
            Effect.fnUntraced(function* (archive) {
                const listing = yield* fs.readFileString(storeFile).pipe(
                    Effect.catchReason('PlatformError', 'NotFound', () => Cause.done(`skipped ${archive} for ${WebStore.dashboard}: ${storeFile} does not exist, which ${deployTarget} requires`)),
                    Effect.flatMap((text) => Listing.decode(text, storeFile)),
                );
                const item = yield* Effect.fromOption(Option.fromNullishOr(listing.item), () => Cause.Done(`skipped ${archive} for ${WebStore.dashboard}: ${storeFile} states no item, which ${deployTarget} creates`));
                const { version } = yield* Manifest.read(archive);
                const held = yield* Effect.fromOption(store, () => Cause.Done(`would publish ${archive} to ${WebStore.dashboard}`));
                const status = yield* held.status(item);
                if (status.live.includes(version)) {
                    return yield* Cause.done(`skipped ${archive} for ${WebStore.dashboard}: ${status.summary}`);
                }
                if (dryRun) {
                    return yield* Cause.done(`would publish ${archive} to ${WebStore.dashboard}: ${status.summary}`);
                }
                yield* held.upload(item, archive);
                yield* Console.log(`${archive} to ${WebStore.dashboard}: ${(yield* held.publish(item)).trim()}`);
            }, Pull.catchDone(Console.log)),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { publish };
