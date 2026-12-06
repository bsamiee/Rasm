import { resolve } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Cause, Effect, Option, Order, Predicate, Result, Schema, SemVer } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    manifest: Schema.optionalKey(Schema.NonEmptyString),
    storeUrl: Schema.optionalKey(Schema.NonEmptyString),
});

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

const compareVersionsDesc = (left: string, right: string): number => {
    const parsedLeft = SemVer.parse(left);
    const parsedRight = SemVer.parse(right);
    return Result.isSuccess(parsedLeft) && Result.isSuccess(parsedRight) ? SemVer.Order(parsedRight.success, parsedLeft.success) : Order.String(right, left);
};

const coversPlatforms = (listed: readonly string[] | undefined, required: readonly string[]): boolean => listed === undefined || listed.length === 0 || (required.length > 0 && Array.difference(required, listed).length === 0);

// --- [COMPOSITION] ---------------------------------------------------------------------

const BlenderVersionActions: ReturnType<typeof versionActions> = versionActions({
    options: Options,
    manifests: (_, { manifest: configured }) => [configured ?? manifest.file],
    readVersion: (text, file) => Effect.map(manifest.parse(text, file), ({ version }) => version),
    writeVersion: Effect.fnUntraced(function* (text, version, file) {
        const { document } = yield* manifest.parse(text, file);
        const updated = patch(text, { ...document, version });
        const verified = yield* manifest.parse(updated, file);
        if (verified.version !== version) {
            return yield* new Cause.UnknownError(verified.version, `${file} states version ${verified.version} once ${version} is written`);
        }
        return updated;
    }),
    readRegistry: Effect.fnUntraced(function* ({ tree, options, manifestPath }, metadata) {
        const file = manifestPath(manifest.file);
        const parsed = yield* manifest.parse(yield* versionActions.readText(tree, file), file);
        const archiveFile = Option.filter(Option.fromNullishOr(metadata['file']), Predicate.isString);
        const archiveManifest = Option.isSome(archiveFile) ? yield* manifest.extract(resolve(tree.root, archiveFile.value)) : undefined;
        const platforms = archiveManifest?.supported ?? parsed.supported ?? [];
        const storeUrl = options.storeUrl ?? manifest.defaultStore;
        const base = storeUrl.replace(/\/+$/u, '');
        const { data } = yield* HttpClient.get(`${base}/api/v1/extensions/`).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.flatMap(HttpClientResponse.schemaBodyJson(ListedExtensions)), Effect.provide(FetchHttpClient.layer));
        const listed = data.filter((entry) => entry.id === parsed.id);
        if (listed.length === 0) {
            return { currentVersion: null, logText: `${storeUrl} holds no extension ${parsed.id}, its first version uploads by hand at ${base}/submit/` };
        }
        const [newest] = listed.filter((entry) => coversPlatforms(entry.platforms, platforms)).toSorted((left, right) => compareVersionsDesc(left.version, right.version));
        const summary = listed.map((entry) => [entry.version, ...(entry.platforms ?? [])].join(' ')).join(', ');
        return { currentVersion: newest?.version ?? null, logText: `${storeUrl} lists ${summary}` };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default BlenderVersionActions;
