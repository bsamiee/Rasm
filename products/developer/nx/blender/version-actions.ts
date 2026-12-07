import { resolve } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Cause, Effect, Order, Predicate, Result, Schema, SemVer } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        manifest: Schema.optionalKey(Schema.NonEmptyString),
        storeUrl: Schema.optionalKey(Schema.NonEmptyString),
    }),
) {}

const ListedExtensions = Schema.Struct({
    data: Schema.Array(
        Schema.Struct({
            id: Schema.String,
            version: Schema.String,
            platforms: Schema.Array(Schema.String).pipe(Schema.optionalKey),
        }),
    ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const compareVersionsDesc = (left: string, right: string): number =>
    Result.match(Result.all([SemVer.parse(left), SemVer.parse(right)]), {
        onFailure: () => Order.String(right, left),
        onSuccess: ([parsedLeft, parsedRight]) => SemVer.Order(parsedRight, parsedLeft),
    });

const coversPlatforms = (listed: readonly string[] | undefined, required: readonly string[]): boolean => listed === undefined || listed.length === 0 || (required.length > 0 && Array.difference(required, listed).length === 0);

// --- [COMPOSITION] ---------------------------------------------------------------------

const BlenderVersionActions: versionActions['Class'] = versionActions({
    options: Options,
    manifests: (_, { manifest: configured }) => [configured ?? manifest.file],
    readVersion: ({ text, file }) => Effect.map(manifest.parse(text, file), ({ version }) => version),
    writeVersion: Effect.fnUntraced(function* ({ text, file }, version) {
        const { document } = yield* manifest.parse(text, file);
        const updated = patch(text, { ...document, version });
        const verified = yield* manifest.parse(updated, file);
        yield* verified.version === version ? Effect.void : Effect.fail(new Cause.UnknownError(verified.version, `${file} states version ${verified.version} once ${version} is written`));
        return updated;
    }),
    readRegistry: Effect.fnUntraced(function* ({ tree, options, manifestPath }, metadata) {
        const file = manifestPath(manifest.file);
        const parsed = yield* manifest.parse(yield* versionActions.readText(tree, file), file);
        const archiveFile = metadata['file'];
        const archiveManifest = Predicate.isString(archiveFile) ? yield* manifest.extract(resolve(tree.root, archiveFile)) : undefined;
        const platforms = archiveManifest?.supported ?? parsed.supported ?? [];
        const storeUrl = options.storeUrl ?? manifest.defaultStore;
        const base = storeUrl.replace(/\/+$/u, '');
        const { data } = yield* HttpClient.get(`${base}/api/v1/extensions/`).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.flatMap(HttpClientResponse.schemaBodyJson(ListedExtensions)), Effect.provide(FetchHttpClient.layer));
        const listed = data.filter((entry) => entry.id === parsed.id);
        return Array.match(listed, {
            onEmpty: () => ({ currentVersion: null, logText: `${storeUrl} holds no extension ${parsed.id}, its first version uploads by hand at ${base}/submit/` }),
            onNonEmpty: (entries) => {
                const [newest] = entries.filter((entry) => coversPlatforms(entry.platforms, platforms)).toSorted((left, right) => compareVersionsDesc(left.version, right.version));
                const summary = entries.map((entry) => [entry.version, ...(entry.platforms ?? [])].join(' ')).join(', ');
                return { currentVersion: newest?.version ?? null, logText: `${storeUrl} lists ${summary}` };
            },
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default BlenderVersionActions;
