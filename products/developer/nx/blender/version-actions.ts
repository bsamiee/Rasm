import { resolve } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Order, Predicate, Result, Schema, SemVer, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Listing = Schema.Struct({ data: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey) })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const BlenderVersionActions: versionActions['Class'] = versionActions({
    options: Schema.Struct({ storeUrl: Manifest.store, platforms: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey) }),
    manifests: [Manifest.file],
    decode: ({ text, file }) => NxWorkspace.decode(Manifest, file, Manifest.decoding)(text),
})({
    readVersion: ({ manifest }) => Effect.succeed(manifest.version),
    writeVersion: ({ text, manifest: { document } }, version) => Effect.succeed(patch(text, { ...document, version })),
    readRegistry: Effect.fnUntraced(function* ({ tree, options, read }, { file }) {
        const { manifest } = yield* read();
        const supported = (Predicate.isString(file) ? (yield* Manifest.extract(resolve(tree.root, file))).supported() : options.platforms) ?? [];
        const { data } = yield* HttpClient.get(new URL('api/v1/extensions/', options.storeUrl)).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.flatMap(HttpClientResponse.schemaBodyJson(Listing)));
        const entries = data.filter((entry) => entry.id === manifest.id);
        const versions = entries.filter(({ platforms = [] }) => Array.isReadonlyArrayEmpty(platforms) || (Array.isReadonlyArrayNonEmpty(supported) && supported.every((each) => platforms.includes(each)))).map(Struct.get('version'));
        return {
            currentVersion: Array.isArrayNonEmpty(versions) ? Array.max(versions, (left, right) => Result.match(Result.all([SemVer.parse(left), SemVer.parse(right)]), { onFailure: () => Order.String(left, right), onSuccess: (pair) => SemVer.Order(...pair) })) : null,
            logText: Array.isArrayNonEmpty(entries)
                ? `${options.storeUrl.href} lists ${entries.map((entry) => [entry.version, ...(entry.platforms ?? [])].join(' ')).join(', ')}`
                : `${options.storeUrl.href} holds no extension ${manifest.id}, its first version uploads by hand at ${new URL('submit/', options.storeUrl).href}`,
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default BlenderVersionActions;
