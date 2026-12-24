import { join } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Release } from '@rasm/nx/release';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Listing } from '@rasm/web-extension/listing';
import { readManifest } from '@rasm/web-extension/manifest.node';
import { WebStore } from '@rasm/web-extension/web-store';
import { Array, Cause, Console, Effect, Option, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const publish = executor(
    Schema.Struct({ dryRun: executor.dryRun, ...WebStore.Names.fields }).annotate({ description: 'Uploads the packed Chrome extension archive to the Chrome Web Store API after gating on HEAD tag and credentials, then submits it for review' }),
    function* ({ dryRun, credential, publisher }, context) {
        const { files, project, root } = context;
        yield* dryRun
            ? Effect.void
            : Effect.flatMap(
                  Release.tag(context),
                  Effect.fromOption(() => Cause.Done(`skipped ${project.name}: no tag at HEAD`)),
              );
        const store = yield* WebStore.connect({ credential, publisher });
        yield* !dryRun && Option.isNone(store) ? new Cause.NoSuchElementError(`${project.name}: ${credential} or ${publisher} not set`) : Effect.void;
        const packed = yield* Effect.flatMap(
            Effect.map(files, Array.head),
            Effect.fromOption(() => new Cause.NoSuchElementError(`${project.name}: its pack wrote no archive`)),
        );
        const archive = join(root, packed);
        const storeFile = join(root, project.data.root, Listing.file);
        const { item } = yield* Effect.flatMap(
            NxWorkspace.decodeOptionalFile(Listing.Json, storeFile, Listing.decoding),
            Effect.fromOption(() => Cause.Done(`skipped ${archive} for ${WebStore.dashboard}: ${storeFile} does not exist`)),
        );
        const id = yield* Effect.fromOption(Option.fromNullishOr(item), () => Cause.Done(`skipped ${archive} for ${WebStore.dashboard}: ${storeFile} states no item, which its first deploy creates`));
        const { version } = yield* readManifest(archive);
        const held = yield* Effect.fromOption(store, () => Cause.Done(`would publish ${archive} to ${WebStore.dashboard}`));
        const status = yield* held.status(id);
        yield* status.live.includes(version) ? Cause.done(`skipped ${archive} for ${WebStore.dashboard}: ${status.summary}`) : Effect.void;
        yield* dryRun ? Cause.done(`would publish ${archive} to ${WebStore.dashboard}: ${status.summary}`) : Effect.void;
        yield* held.upload(id, archive);
        yield* Console.log(`${archive} to ${WebStore.dashboard}: ${(yield* held.publish(id)).trim()}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { publish };
