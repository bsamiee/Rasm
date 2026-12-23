import { join } from 'node:path';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { executor } from '@rasm/nx/executor';
import { Release } from '@rasm/nx/release';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Listing } from '@rasm/web-extension/listing';
import { readManifest } from '@rasm/web-extension/manifest.node';
import { WebStore } from '@rasm/web-extension/web-store';
import { Cause, Console, Effect, Option, Pull, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const publish = executor(
    Schema.Struct({ dryRun: executor.dryRun, ...WebStore.Names.fields, deployTarget: executor.defaulted(Schema.String, 'deploy', 'Target that creates store.json and its item ID when absent') }).annotate({
        description: 'Uploads packed Chrome extension archives to the Chrome Web Store API after gating on HEAD tag and credentials, then submits them for review',
    }),
    function* ({ dryRun, credential, publisher, deployTarget }, context) {
        const [released, store] = yield* Effect.all([Release.tag(context), WebStore.connect({ credential, publisher })], { concurrency: 'unbounded' });
        const stop = (reason: string) => (dryRun ? Console.log(`dry-run ${context.project.name}: ${reason}`) : Cause.done(`skipped ${context.project.name}: ${reason}`));
        yield* Option.isNone(released) ? stop('no tag at HEAD') : Effect.void;
        yield* Option.isNone(store) ? stop(`${credential} or ${publisher} not set`) : Effect.void;
        const storeFile = join(context.root, context.project.data.root, Listing.file);
        const stated = yield* NxWorkspace.decodeOptionalFile(Listing.Json, storeFile, Listing.decoding);
        yield* Effect.forEach(
            (yield* context.files).filter(ZipArchive.isFinished).map((file) => join(context.root, file)),
            Effect.fnUntraced(function* (archive) {
                const listing = yield* Effect.fromOption(stated, () => Cause.Done(`skipped ${archive} for ${WebStore.dashboard}: ${storeFile} does not exist, which ${deployTarget} requires`));
                const item = yield* Effect.fromOption(Option.fromNullishOr(listing.item), () => Cause.Done(`skipped ${archive} for ${WebStore.dashboard}: ${storeFile} states no item, which ${deployTarget} creates`));
                const { version } = yield* readManifest(archive);
                const held = yield* Effect.fromOption(store, () => Cause.Done(`would publish ${archive} to ${WebStore.dashboard}`));
                const status = yield* held.status(item);
                yield* status.live.includes(version) ? Cause.done(`skipped ${archive} for ${WebStore.dashboard}: ${status.summary}`) : Effect.void;
                yield* dryRun ? Cause.done(`would publish ${archive} to ${WebStore.dashboard}: ${status.summary}`) : Effect.void;
                yield* held.upload(item, archive);
                yield* Console.log(`${archive} to ${WebStore.dashboard}: ${(yield* held.publish(item)).trim()}`);
            }, Pull.catchDone(Console.log)),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { publish };
