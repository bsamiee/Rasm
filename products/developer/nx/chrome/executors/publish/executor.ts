import { join } from 'node:path';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { executor } from '@rasm/nx/executor';
import { tagAtHead } from '@rasm/nx/release/tag-at-head';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ExtensionManifest } from '@rasm/web-extension/manifest';
import { WebStoreClient } from '@rasm/web-extension/web-store/client';
import { WebStoreItem } from '@rasm/web-extension/web-store/item';
import { Array, Cause, Config, Console, Effect, Option, Schema } from 'effect';
import { StoreCredentials } from '#/store-credentials';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const publish = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        ...StoreCredentials.fields,
        staged: executor.defaulted(Schema.Boolean, false, 'Holds the approved version until the publisher releases it, in place of releasing it on approval'),
        deployPercentage: Schema.optionalKey(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 100 })).annotate({ description: 'Percentage of users the version reaches first, the value the dashboard holds where omitted' })),
        blockOnWarnings: executor.defaulted(Schema.Boolean, false, 'Fails the submission on any warning of the Chrome Web Store'),
    }).annotate({ description: 'Uploads the packed Chrome extension archive to the Chrome Web Store API after gating on HEAD tag and credentials, then submits it for review' }),
    function* ({ dryRun, credential, publisher, staged, deployPercentage, blockOnWarnings }, context) {
        const { files, project, root } = context;
        yield* tagAtHead(context, { dryRun });
        const { config } = StoreCredentials.make({ credential, publisher });
        const credentials = yield* dryRun ? Config.option(config) : Effect.asSome(config);
        const packed = yield* Effect.flatMap(
            Effect.map(files, Array.head),
            Effect.fromOption(() => new Cause.NoSuchElementError(`${project.name}: its pack wrote no archive`)),
        );
        const archive = join(root, packed);
        const storeFile = join(root, project.data.root, WebStoreItem.file);
        const { itemId } = yield* Effect.flatMap(
            NxWorkspace.decodeOptionalFile(WebStoreItem.Json, storeFile, WebStoreItem.decodeOptions),
            Effect.fromOption(() => Cause.Done(`skipped ${archive} for ${WebStoreClient.dashboardUrl}: ${storeFile} does not exist`)),
        );
        const id = yield* Effect.fromOption(Option.fromNullishOr(itemId), () => Cause.Done(`skipped ${archive} for ${WebStoreClient.dashboardUrl}: ${storeFile} states no itemId, which its first deploy creates`));
        const { version } = yield* Effect.flatMap(ZipArchive.read(archive, ExtensionManifest.file), (bytes) => NxWorkspace.decode(ExtensionManifest.Json, `${archive}/${ExtensionManifest.file}`)(new TextDecoder().decode(bytes)));
        const store = yield* Effect.flatMap(
            Effect.fromOption(credentials, () => Cause.Done(`would publish ${archive} to ${WebStoreClient.dashboardUrl}`)),
            WebStoreClient.make,
        );
        const status = yield* store.status(id);
        yield* status.versions.includes(version) ? Cause.done(`skipped ${archive} for ${WebStoreClient.dashboardUrl}: ${status.summary}`) : Effect.void;
        yield* dryRun ? Cause.done(`would publish ${archive} to ${WebStoreClient.dashboardUrl}: ${status.summary}`) : Effect.void;
        yield* store.upload(id, archive);
        const { state, warnings } = yield* store.publish(id, { publishType: staged ? 'STAGED_PUBLISH' : 'DEFAULT_PUBLISH', blockOnWarnings, ...(deployPercentage !== undefined && { deployInfos: [{ deployPercentage }] }) });
        yield* Console.log(`${archive} to ${WebStoreClient.dashboardUrl}: ${[state, ...warnings].join(', ')}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { publish };
