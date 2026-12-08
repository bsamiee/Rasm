import { resolve } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Effect, Option, Order, Predicate, Result, Schema, SemVer, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { BlenderError } from '#/errors';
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
        return yield* decode({ text: updated, file }).pipe(
            Effect.filterOrFail(
                (written) => written.version === version,
                (written) => BlenderError.of({ _tag: 'Mismatch', expected: version, actual: written.version }, file)(),
            ),
            Effect.as(updated),
        );
    }),
    readRegistry: Effect.fnUntraced(function* ({ tree, options, read }, metadata) {
        const { manifest } = yield* read();
        const { supported = [] } = yield* Option.match(Option.liftPredicate(metadata['file'], Predicate.isString), {
            onNone: () => Effect.succeed(manifest),
            onSome: (archive) => Manifest.extract(resolve(tree.root, archive)),
        });
        const { data } = yield* HttpClient.get(new URL('api/v1/extensions/', options.storeUrl)).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.flatMap(HttpClientResponse.schemaBodyJson(Listing)));
        return Array.match(
            data.filter((entry) => entry.id === manifest.id),
            {
                onEmpty: () => ({ currentVersion: null, logText: `${options.storeUrl.href} holds no extension ${manifest.id}, its first version uploads by hand at ${new URL('submit/', options.storeUrl).href}` }),
                onNonEmpty: (entries) => ({
                    currentVersion: Option.liftPredicate(entries.filter(({ platforms = [] }) => Array.isReadonlyArrayEmpty(platforms) || (Array.isReadonlyArrayNonEmpty(supported) && supported.every((each) => platforms.includes(each)))).map(Struct.get('version')), Array.isArrayNonEmpty).pipe(
                        Option.map(Array.max((left: string, right: string) => Result.match(Result.all([SemVer.parse(left), SemVer.parse(right)]), { onFailure: () => Order.String(left, right), onSuccess: (pair) => SemVer.Order(...pair) }))),
                        Option.getOrNull,
                    ),
                    logText: `${options.storeUrl.href} lists ${entries.map((entry) => [entry.version, ...(entry.platforms ?? [])].join(' ')).join(', ')}`,
                }),
            },
        );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default BlenderVersionActions;
