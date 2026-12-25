import { Array, type Config, Context, DateTime, Effect, Function, Layer, Option, Predicate, type Redacted, Schedule, Schema, SchemaTransformation, Stream, Struct } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { ExtensionError } from '#/errors';
import { ExtensionManifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

const withDefault = <S extends Schema.Top>(schema: S, value: S['Encoded']) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(value)));
const Count = withDefault(Schema.FiniteFromString, '0');
const CalendarDate = Schema.Struct({ year: Schema.Int, month: Schema.Int, day: Schema.Int }).pipe(Schema.decodeTo(Schema.DateTimeUtc, SchemaTransformation.transform({ decode: (date) => DateTime.makeUnsafe(date), encode: (date) => Struct.pick(DateTime.toPartsUtc(date), ['year', 'month', 'day']) })));
const Revision = Schema.optionalKey(Schema.Struct({ state: Schema.String, distributionChannels: Schema.Array(Schema.Struct({ crxVersion: ExtensionManifest.fields.version, deployPercentage: Schema.optionalKey(Schema.Finite) })) }));

class Status extends Schema.Class<Status, { readonly brand: unique symbol }>('Status')({ publishedItemRevisionStatus: Revision, submittedItemRevisionStatus: Revision, takenDown: withDefault(Schema.Boolean, false), warned: withDefault(Schema.Boolean, false), lastAsyncUploadState: Schema.optionalKey(Schema.String) }) {
    get revisions() {
        return [this.publishedItemRevisionStatus, this.submittedItemRevisionStatus].filter(Predicate.isNotUndefined);
    }

    get versions() {
        return this.revisions.filter(({ state }) => !['REJECTED', 'CANCELLED'].includes(state)).flatMap(({ distributionChannels }) => distributionChannels.map(Struct.get('crxVersion')));
    }

    get latestVersion() {
        return Array.match(this.versions, { onEmpty: Function.constNull, onNonEmpty: Array.max(ExtensionManifest.versionOrder) });
    }

    get summary() {
        return [...this.revisions.map(({ state, distributionChannels }) => `${distributionChannels.map(Struct.get('crxVersion')).join(' ')} ${state}`), ...Array.filter(['takenDown', 'warned'] as const, (flag) => this[flag])].join(', ') || 'no version';
    }
}

const Upload = Schema.Struct({ uploadState: Schema.optionalKey(Schema.String) });
const Publication = Schema.Struct({ state: Schema.String, warningInfo: withDefault(Schema.Struct({ warnings: withDefault(Schema.Array(Schema.Struct({ description: Schema.String })), []) }), {}) });
const Ratings = Schema.Struct({ rating: withDefault(Schema.Finite, 0), ...Struct.Record(['ratingCount', 'nonEmptyReviewCount', 'oneStarRatingCount', 'twoStarRatingCount', 'threeStarRatingCount', 'fourStarRatingCount', 'fiveStarRatingCount'], Count) });
const Review = Schema.Struct({ name: Schema.String, createTime: Schema.DateTimeUtcFromString, rating: Schema.Int, comment: withDefault(Schema.String, ''), authorInfo: withDefault(Schema.Struct({ displayName: withDefault(Schema.String, '') }), {}) });
const Metrics = Schema.Struct({ date: CalendarDate, dimensionValues: withDefault(Schema.Array(Schema.String), []), metricValues: withDefault(Schema.Array(Schema.Struct({ metric: Schema.String, value: Count, uniqueUserCount: Schema.optionalKey(Schema.FiniteFromString) })), []) });

interface Credentials {
    readonly publisher: string;
    readonly token: Redacted.Redacted;
}

class WebStoreClient extends Context.Service<WebStoreClient>()('@rasm/web-extension/web-store/client/WebStoreClient', {
    make: Effect.fnUntraced(function* ({ publisher, token }: Credentials) {
        const client = (yield* HttpClient.HttpClient).pipe(
            HttpClient.mapRequest(Function.flow(HttpClientRequest.prependUrl('https://chromewebstore.googleapis.com'), HttpClientRequest.bearerToken(token))),
            HttpClient.filterStatusOk,
            HttpClient.transformResponse(Effect.catchReason('HttpClientError', 'StatusCodeError', ({ response }, error) => Effect.flatMap(response.text, (detail) => Effect.fail(ExtensionError.of({ _tag: 'Refused', detail }, response.request.url, error))))),
        );
        const pathOf = (itemId: string, operation: string) => `v2/publishers/${encodeURIComponent(publisher)}/items/${encodeURIComponent(itemId)}${operation}`;
        const read = <A, I, R>(itemId: string, operation: string, body: Schema.Codec<A, I, R>, urlParams: readonly (readonly [string, string | number | undefined])[] = []) => Effect.flatMap(client.get(`/${pathOf(itemId, operation)}`, { urlParams }), HttpClientResponse.schemaBodyJson(body));
        const change = (itemId: string, operation: string, body?: object) => client.post(`/${pathOf(itemId, operation)}`, body && { body: HttpBody.jsonUnsafe(body) });
        const pages = <A, I, R>(itemId: string, operation: string, key: string, row: Schema.Codec<A, I, R>, urlParams: readonly (readonly [string, string | number | undefined])[]) => {
            const page = Schema.Struct({ nextPageToken: Schema.OptionFromOptionalKey(Schema.String), rows: withDefault(Schema.Array(row), []) }).pipe(Schema.encodeKeys({ rows: key }));
            return Stream.paginate(Option.none<string>(), (pageToken) => Effect.map(read(itemId, operation, page, [...urlParams, ['pageToken', Option.getOrUndefined(pageToken)]]), ({ rows, nextPageToken }) => [rows, Option.map(nextPageToken, Option.some)] as const));
        };
        const status = (itemId: string) => read(itemId, ':fetchStatus', Status);
        return {
            status,
            upload: Effect.fnUntraced(function* (itemId: string, archive: string) {
                const request = yield* HttpClientRequest.bodyFile(HttpClientRequest.post(`/upload/${pathOf(itemId, ':upload')}`), archive, { contentType: 'application/zip' });
                const { uploadState } = yield* Effect.flatMap(client.execute(request), HttpClientResponse.schemaBodyJson(Upload));
                const awaitProcessing = status(itemId).pipe(Effect.repeat({ schedule: Schedule.spaced('2 seconds'), until: ({ lastAsyncUploadState }) => lastAsyncUploadState !== 'IN_PROGRESS' }), Effect.map(Struct.get('lastAsyncUploadState')));
                const state = uploadState === 'IN_PROGRESS' ? yield* awaitProcessing : uploadState;
                return yield* state === 'SUCCEEDED' ? Effect.void : Effect.fail(ExtensionError.of({ _tag: 'Refused', detail: state ?? 'UNKNOWN' }, `${archive} upload`));
            }),
            publish: (itemId: string, options?: { readonly publishType?: 'DEFAULT_PUBLISH' | 'STAGED_PUBLISH'; readonly deployInfos?: readonly { readonly deployPercentage: number }[]; readonly skipReview?: boolean; readonly blockOnWarnings?: boolean }) =>
                change(itemId, ':publish', options).pipe(
                    Effect.flatMap(HttpClientResponse.schemaBodyJson(Publication)),
                    Effect.map(({ state, warningInfo }) => ({ state, warnings: warningInfo.warnings.map(Struct.get('description')) })),
                ),
            cancelSubmission: (itemId: string) => Effect.asVoid(change(itemId, ':cancelSubmission')),
            rollOut: (itemId: string, deployPercentage: number) => Effect.asVoid(change(itemId, ':setPublishedDeployPercentage', { deployPercentage })),
            rollBack: (itemId: string, options: { readonly targetCrxVersion: string; readonly newVersion: string; readonly rollbackReason: string; readonly validateOnly?: boolean }) => Effect.asVoid(change(itemId, ':rollback', options)),
            ratings: (itemId: string) => read(itemId, '/ratingSummary', Ratings),
            reviews: (itemId: string, options: { readonly filter?: string; readonly orderBy?: string } = {}) => pages(itemId, ':fetchReviews', 'reviews', Review, Object.entries(options)),
            metrics: (
                itemId: string,
                {
                    metrics,
                    dimension,
                    from,
                    to,
                }: {
                    readonly metrics: Array.NonEmptyReadonlyArray<'installs' | 'installs-7d' | 'uninstalls' | 'users' | 'users-7d' | 'impressions' | 'page-views'>;
                    readonly dimension?: 'os' | 'app-version' | 'country' | 'install-source' | 'install-type' | 'language' | 'enabled' | `utm-${'campaign' | 'content' | 'medium' | 'source' | 'term'}`;
                    readonly from: DateTime.Utc;
                    readonly to: DateTime.Utc;
                },
            ) => {
                const dates = Object.entries({ firstDate: from, lastDate: to }).flatMap(([name, date]) => Object.entries(encodeDate(date)).map(([part, value]) => [`timeSpec.${name}.${part}`, value] as const));
                return pages(itemId, ':queryMetrics', 'metricRows', Metrics, [...metrics.map((metric) => ['metrics', metric] as const), ['dimensions', dimension], ...dates]);
            },
        };
    }),
}) {
    static readonly dashboardUrl = 'https://chrome.google.com/webstore/devconsole';

    static readonly layer = (credentials: Credentials) => Layer.effect(this, this.make(credentials));

    static readonly layerConfig = (credentials: Config.Config<Credentials>) => credentials.pipe(Effect.flatMap(this.make), Layer.effect(this));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeDate = Schema.encodeSync(CalendarDate);

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebStoreClient };
