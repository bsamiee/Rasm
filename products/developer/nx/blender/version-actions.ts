import { resolve } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { NxError } from '@rasm/nx/errors';
import { versionActions } from '@rasm/nx/release/version-actions';
import { Array, Effect, Order, Predicate, Result, Schema, SemVer, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Listing = Schema.Struct({ data: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey) })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const BlenderVersionActions: versionActions['Class'] = versionActions({
    options: Schema.Struct({ storeUrl: Manifest.store }),
    manifests: [Manifest.file],
    decode: ({ text, file }) => Manifest.parse(text, file),
})({
    readVersion: ({ manifest }) => Effect.succeed(manifest.version),
    writeVersion: Effect.fnUntraced(function* ({ text, file, manifest: { document } }, version, { decode }) {
        const updated = patch(text, { ...document, version });
        const written = yield* decode({ text: updated, file });
        return written.version === version ? updated : yield* NxError.of({ _tag: 'Mismatch', field: 'version', expected: version, actual: written.version }, file);
    }),
    readRegistry: Effect.fnUntraced(function* ({ tree, options, read }, { file }) {
        const { manifest } = yield* read();
        const { supported = [] } = Predicate.isString(file) ? yield* Manifest.extract(resolve(tree.root, file)) : manifest;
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
