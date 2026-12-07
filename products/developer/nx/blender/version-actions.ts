import { resolve } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Effect, Option, Order, Predicate, Result, Schema, SemVer, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { BlenderError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        manifest: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(Manifest.file))),
        storeUrl: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(Manifest.store))),
    }),
) {}

const Listing = Schema.Struct({ data: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, platforms: Schema.optionalKey(Schema.Array(Schema.String)) })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const BlenderVersionActions: versionActions['Class'] = versionActions({
    options: Options,
    manifests: (_, { manifest }) => [manifest],
    readVersion: ({ text, file }) => Effect.map(Manifest.parse(text, file), Struct.get('version')),
    writeVersion: Effect.fnUntraced(function* ({ text, file }, version) {
        const { document } = yield* Manifest.parse(text, file);
        const updated = patch(text, { ...document, version });
        return yield* Manifest.parse(updated, file).pipe(
            Effect.filterOrFail(
                (written) => written.version === version,
                (written) => BlenderError.of({ _tag: 'Mismatch', expected: version, actual: written.version }, file)(),
            ),
            Effect.as(updated),
        );
    }),
    readRegistry: Effect.fnUntraced(function* ({ tree, options, manifestPath }, metadata) {
        const file = manifestPath(Manifest.file);
        const declared = yield* Manifest.parse(yield* versionActions.readText(tree, file), file);
        const { supported = [] } = yield* Option.match(Option.liftPredicate(metadata['file'], Predicate.isString), {
            onNone: () => Effect.succeed(declared),
            onSome: (archive) => Manifest.extract(resolve(tree.root, archive)),
        });
        const base = options.storeUrl.replace(/\/+$/u, '');
        const { data } = yield* HttpClient.get(`${base}/api/v1/extensions/`).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.flatMap(HttpClientResponse.schemaBodyJson(Listing)), Effect.provide(FetchHttpClient.layer));
        return Array.match(
            data.filter((entry) => entry.id === declared.id),
            {
                onEmpty: () => ({ currentVersion: null, logText: `${options.storeUrl} holds no extension ${declared.id}, its first version uploads by hand at ${base}/submit/` }),
                onNonEmpty: (entries) => ({
                    currentVersion: Option.liftPredicate(entries.filter(({ platforms = [] }) => Array.isReadonlyArrayEmpty(platforms) || (Array.isReadonlyArrayNonEmpty(supported) && supported.every((each) => platforms.includes(each)))).map(Struct.get('version')), Array.isArrayNonEmpty).pipe(
                        Option.map(Array.max((left: string, right: string) => Result.match(Result.all([SemVer.parse(left), SemVer.parse(right)]), { onFailure: () => Order.String(left, right), onSuccess: (pair) => SemVer.Order(...pair) }))),
                        Option.getOrNull,
                    ),
                    logText: `${options.storeUrl} lists ${entries.map((entry) => [entry.version, ...(entry.platforms ?? [])].join(' ')).join(', ')}`,
                }),
            },
        );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default BlenderVersionActions;
