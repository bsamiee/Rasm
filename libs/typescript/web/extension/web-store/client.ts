import { Array, Config, Data, DateTime, Effect, Function, Option, Predicate, Schedule, Schema, SchemaTransformation, Stream, Struct } from 'effect';
import { HttpBody, HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { ExtensionError } from '#/errors';
import { ExtensionManifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

const absent = <S extends Schema.Top>(schema: S, value: S['Encoded']) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(value)));
const variable = (description: string, value: string) => absent(Schema.String.annotate({ description, default: value }), value);
const Count = absent(Schema.FiniteFromString, '0');
const CalendarDate = Schema.Struct({ year: Schema.Int, month: Schema.Int, day: Schema.Int }).pipe(Schema.decodeTo(Schema.DateTimeUtc, SchemaTransformation.transform({ decode: (date) => DateTime.makeUnsafe(date), encode: (date) => Struct.pick(DateTime.toPartsUtc(date), ['year', 'month', 'day']) })));
const Revision = Schema.optionalKey(Schema.Struct({ state: Schema.String, distributionChannels: Schema.Array(Schema.Struct({ crxVersion: ExtensionManifest.fields.version, deployPercentage: Schema.optionalKey(Schema.Finite) })) }));
const Page = { nextPageToken: Schema.OptionFromOptionalKey(Schema.String) };

class Status extends Schema.Class<Status, { readonly brand: unique symbol }>('Status')({ publishedItemRevisionStatus: Revision, submittedItemRevisionStatus: Revision, takenDown: absent(Schema.Boolean, false), warned: absent(Schema.Boolean, false), lastAsyncUploadState: Schema.optionalKey(Schema.String) }) {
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

class WebStoreClient extends Data.Class<{ readonly client: HttpClient.HttpClient.With<HttpClientError.HttpClientError | ExtensionError>; readonly publisher: string }> {
    static readonly dashboard = 'https://chrome.google.com/webstore/devconsole';
    static readonly Variables = Schema.Struct({ credential: variable('Environment variable holding the Chrome Web Store OAuth access token', 'CHROME_WEB_STORE_TOKEN'), publisher: variable('Environment variable holding the Chrome Web Store publisher ID', 'CHROME_WEB_STORE_PUBLISHER') });
    static readonly connect = Effect.fnUntraced(function* (variables: typeof WebStoreClient.Variables.Type) {
        const [stated, client] = yield* Effect.all([Config.option(Config.all({ token: Config.NonEmptyString(variables.credential), publisher: Config.NonEmptyString(variables.publisher) })), HttpClient.HttpClient]);
        return Option.map(
            stated,
            ({ token, publisher }) =>
                new WebStoreClient({
                    publisher,
                    client: client.pipe(
                        HttpClient.mapRequest(Function.flow(HttpClientRequest.prependUrl('https://chromewebstore.googleapis.com'), HttpClientRequest.bearerToken(token))),
                        HttpClient.filterStatusOk,
                        HttpClient.transformResponse(Effect.catchReason('HttpClientError', 'StatusCodeError', ({ response }, error) => Effect.flatMap(response.text, (answer) => Effect.fail(ExtensionError.of({ _tag: 'Refused', detail: answer }, response.request.url, error))))),
                    ),
                }),
        );
    });
    static readonly #answer = {
        status: HttpClientResponse.schemaBodyJson(Status),
        upload: HttpClientResponse.schemaBodyJson(Schema.Struct({ uploadState: Schema.optionalKey(Schema.String) })),
        publish: HttpClientResponse.schemaBodyJson(Schema.Struct({ state: Schema.String, warningInfo: absent(Schema.Struct({ warnings: absent(Schema.Array(Schema.Struct({ description: Schema.String })), []) }), {}) })),
        ratings: HttpClientResponse.schemaBodyJson(Schema.Struct({ rating: absent(Schema.Finite, 0), ...Struct.Record(['ratingCount', 'nonEmptyReviewCount', 'oneStarRatingCount', 'twoStarRatingCount', 'threeStarRatingCount', 'fourStarRatingCount', 'fiveStarRatingCount'], Count) })),
        reviews: HttpClientResponse.schemaBodyJson(
            Schema.Struct({ ...Page, reviews: absent(Schema.Array(Schema.Struct({ name: Schema.String, createTime: Schema.DateTimeUtcFromString, rating: Schema.Int, comment: absent(Schema.String, ''), authorInfo: absent(Schema.Struct({ displayName: absent(Schema.String, '') }), {}) })), []) }),
        ),
        metrics: HttpClientResponse.schemaBodyJson(
            Schema.Struct({
                ...Page,
                metricRows: absent(Schema.Array(Schema.Struct({ date: CalendarDate, dimensionValues: absent(Schema.Array(Schema.String), []), metricValues: absent(Schema.Array(Schema.Struct({ metric: Schema.String, value: Count, uniqueUserCount: Schema.optionalKey(Schema.FiniteFromString) })), []) })), []),
            }),
        ),
    };

    #path(itemId: string) {
        return `publishers/${encodeURIComponent(this.publisher)}/items/${encodeURIComponent(itemId)}`;
    }

    #post(itemId: string, verb: string, body?: object) {
        return this.client.post(`/v2/${this.#path(itemId)}:${verb}`, body && { body: HttpBody.jsonUnsafe(body) });
    }

    status(itemId: string) {
        return Effect.flatMap(this.client.get(`/v2/${this.#path(itemId)}:fetchStatus`), WebStoreClient.#answer.status);
    }

    upload(itemId: string, archive: string) {
        return HttpClientRequest.bodyFile(HttpClientRequest.post(`/upload/v2/${this.#path(itemId)}:upload`), archive, { contentType: 'application/zip' }).pipe(
            Effect.flatMap((request) => this.client.execute(request)),
            Effect.flatMap(WebStoreClient.#answer.upload),
            Effect.map(Struct.get('uploadState')),
            Effect.filterOrElse(
                (state) => state !== 'IN_PROGRESS',
                () => this.status(itemId).pipe(Effect.repeat({ schedule: Schedule.spaced('2 seconds').pipe(Schedule.upTo({ duration: '5 minutes' })), until: ({ lastAsyncUploadState }) => lastAsyncUploadState !== 'IN_PROGRESS' }), Effect.map(Struct.get('lastAsyncUploadState'))),
            ),
            Effect.filterOrFail(
                (state) => state === 'SUCCEEDED',
                (state) => ExtensionError.of({ _tag: 'Refused', detail: state ?? 'UNKNOWN' }, `${archive} upload`),
            ),
            Effect.asVoid,
        );
    }

    publish(itemId: string, options?: { readonly publishType?: 'DEFAULT_PUBLISH' | 'STAGED_PUBLISH'; readonly deployInfos?: readonly { readonly deployPercentage: number }[]; readonly skipReview?: boolean; readonly blockOnWarnings?: boolean }) {
        return Effect.flatMap(this.#post(itemId, 'publish', options), WebStoreClient.#answer.publish).pipe(Effect.map(({ state, warningInfo }) => ({ state, warnings: warningInfo.warnings.map(Struct.get('description')) })));
    }

    cancelSubmission(itemId: string) {
        return Effect.asVoid(this.#post(itemId, 'cancelSubmission'));
    }

    rollOut(itemId: string, deployPercentage: number) {
        return Effect.asVoid(this.#post(itemId, 'setPublishedDeployPercentage', { deployPercentage }));
    }

    rollBack(itemId: string, options: { readonly targetCrxVersion: string; readonly newVersion: string; readonly rollbackReason: string; readonly validateOnly?: boolean }) {
        return Effect.asVoid(this.#post(itemId, 'rollback', options));
    }

    ratings(itemId: string) {
        return Effect.flatMap(this.client.get(`/v2/${this.#path(itemId)}/ratingSummary`), WebStoreClient.#answer.ratings);
    }

    reviews(itemId: string, options: { readonly filter?: string; readonly orderBy?: string } = {}) {
        return Stream.paginate(Option.none<string>(), (pageToken) =>
            this.client.get(`/v2/${this.#path(itemId)}:fetchReviews`, { urlParams: { ...options, pageToken: Option.getOrUndefined(pageToken) } }).pipe(
                Effect.flatMap(WebStoreClient.#answer.reviews),
                Effect.map(({ reviews, nextPageToken }) => [reviews, Option.map(nextPageToken, Option.some)] as const),
            ),
        );
    }

    metrics(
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
    ) {
        const dates = Object.entries({ firstDate: from, lastDate: to }).flatMap(([name, date]) => Object.entries(encodeDate(date)).map(([part, value]) => [`timeSpec.${name}.${part}`, value] as const));
        return Stream.paginate(Option.none<string>(), (pageToken) =>
            this.client.get(`/v2/${this.#path(itemId)}:queryMetrics`, { urlParams: [...metrics.map((metric) => ['metrics', metric] as const), ['dimensions', dimension], ...dates, ['pageToken', Option.getOrUndefined(pageToken)]] }).pipe(
                Effect.flatMap(WebStoreClient.#answer.metrics),
                Effect.map(({ metricRows, nextPageToken }) => [metricRows, Option.map(nextPageToken, Option.some)] as const),
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeDate = Schema.encodeSync(CalendarDate);

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebStoreClient };
