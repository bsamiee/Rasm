import { resolve } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { versionActions } from '@rasm/nx/release/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Predicate, Schema, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { BlenderManifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

const Listing = Schema.Struct({ data: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey) })) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const BlenderVersionActions = versionActions({
    options: Schema.Struct({ storeUrl: BlenderManifest.extensionsPlatform, platforms: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey) }),
    manifests: [BlenderManifest.file],
    manifest: ({ text, file }) => NxWorkspace.decode(BlenderManifest, file, BlenderManifest.decoding)(text),
})({
    readVersion: ({ manifest }) => manifest.version,
    writeVersion: ({ text, manifest: { document } }, version) => patch(text, { ...document, version }),
    readRegistry: Effect.fnUntraced(function* ({ tree, options, read }, { file }) {
        const { manifest } = yield* read();
        const supportedPlatforms = (Predicate.isString(file) ? (yield* BlenderManifest.fromArchive(resolve(tree.root, file))).supportedPlatforms : options.platforms) ?? [];
        const { data } = yield* HttpClient.get(new URL('api/v1/extensions/', options.storeUrl)).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.flatMap(HttpClientResponse.schemaBodyJson(Listing)));
        const entries = data.filter((entry) => entry.id === manifest.id);
        return {
            versions: entries.filter(({ platforms = [] }) => platforms.length === 0 || (supportedPlatforms.length > 0 && supportedPlatforms.every((each) => platforms.includes(each)))).map(Struct.get('version')),
            logText: Array.isArrayNonEmpty(entries)
                ? `${options.storeUrl.href} lists ${entries.map((entry) => [entry.version, ...(entry.platforms ?? [])].join(' ')).join(', ')}`
                : `${options.storeUrl.href} holds no extension ${manifest.id}, its first version uploads by hand at ${new URL('submit/', options.storeUrl).href}`,
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default BlenderVersionActions;
