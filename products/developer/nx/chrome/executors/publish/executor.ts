import { join } from 'node:path';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { executor } from '@rasm/nx/executor';
import { Release } from '@rasm/nx/release';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ExtensionManifest } from '@rasm/web-extension/manifest';
import { WebStoreClient } from '@rasm/web-extension/web-store/client';
import { WebStoreItem } from '@rasm/web-extension/web-store/item';
import { Array, Cause, Console, Effect, Option, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const publish = executor(
    Schema.Struct({ dryRun: executor.dryRun, ...WebStoreClient.Variables.fields }).annotate({ description: 'Uploads the packed Chrome extension archive to the Chrome Web Store API after gating on HEAD tag and credentials, then submits it for review' }),
    function* ({ dryRun, credential, publisher }, context) {
        const { files, project, root } = context;
        yield* dryRun ? Effect.void : Release.tag(context, { dryRun });
        const store = yield* WebStoreClient.connect({ credential, publisher });
        yield* !dryRun && Option.isNone(store) ? new Cause.NoSuchElementError(`${project.name}: ${credential} or ${publisher} not set`) : Effect.void;
        const packed = yield* Effect.flatMap(
            Effect.map(files, Array.head),
            Effect.fromOption(() => new Cause.NoSuchElementError(`${project.name}: its pack wrote no archive`)),
        );
        const archive = join(root, packed);
        const storeFile = join(root, project.data.root, WebStoreItem.file);
        const { itemId } = yield* Effect.flatMap(
            NxWorkspace.decodeOptionalFile(WebStoreItem.Json, storeFile, WebStoreItem.decoding),
            Effect.fromOption(() => Cause.Done(`skipped ${archive} for ${WebStoreClient.dashboard}: ${storeFile} does not exist`)),
        );
        const id = yield* Effect.fromOption(Option.fromNullishOr(itemId), () => Cause.Done(`skipped ${archive} for ${WebStoreClient.dashboard}: ${storeFile} states no itemId, which its first deploy creates`));
        const { version } = yield* Effect.flatMap(ZipArchive.read(archive, ExtensionManifest.file), (bytes) => NxWorkspace.decode(ExtensionManifest.Json, `${archive}/${ExtensionManifest.file}`)(new TextDecoder().decode(bytes)));
        const held = yield* Effect.fromOption(store, () => Cause.Done(`would publish ${archive} to ${WebStoreClient.dashboard}`));
        const status = yield* held.status(id);
        yield* status.versions.includes(version) ? Cause.done(`skipped ${archive} for ${WebStoreClient.dashboard}: ${status.summary}`) : Effect.void;
        yield* dryRun ? Cause.done(`would publish ${archive} to ${WebStoreClient.dashboard}: ${status.summary}`) : Effect.void;
        yield* held.upload(id, archive);
        const { state, warnings } = yield* held.publish(id);
        yield* Console.log(`${archive} to ${WebStoreClient.dashboard}: ${[state, ...warnings].join(', ')}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { publish };
