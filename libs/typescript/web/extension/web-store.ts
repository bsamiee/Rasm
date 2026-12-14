import { Array, Config, Data, Effect, Function, Option, Predicate, Schedule, Schema, Struct } from 'effect';
import { HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { ExtensionError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Revision = Schema.optionalKey(Schema.Struct({ state: Schema.String, distributionChannels: Schema.Array(Schema.Struct({ crxVersion: Manifest.fields.version })) }));
const Flag = Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)));

class Status extends Schema.Class<Status, { readonly brand: unique symbol }>('Status')({
    publishedItemRevisionStatus: Revision,
    submittedItemRevisionStatus: Revision,
    takenDown: Flag,
    warned: Flag,
    lastAsyncUploadState: Schema.optionalKey(Schema.String),
}) {
    get revisions() {
        return [this.publishedItemRevisionStatus, this.submittedItemRevisionStatus].filter(Predicate.isNotUndefined);
    }

    get live() {
        return this.revisions.filter(({ state }) => !['REJECTED', 'CANCELLED'].includes(state)).flatMap(({ distributionChannels }) => distributionChannels.map(Struct.get('crxVersion')));
    }

    get latest() {
        return Array.match(this.live, { onEmpty: Function.constNull, onNonEmpty: Array.max(Manifest.order) });
    }

    get summary() {
        return [...this.revisions.map(({ state, distributionChannels }) => `${distributionChannels.map(Struct.get('crxVersion')).join(' ')} ${state}`), ...Array.filter(['takenDown', 'warned'] as const, (flag) => this[flag])].join(', ') || 'no version';
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class WebStore extends Data.Class<{ readonly client: HttpClient.HttpClient.With<HttpClientError.HttpClientError | ExtensionError>; readonly publisher: string }> {
    static readonly Status = Status;
    static readonly dashboard = 'https://chrome.google.com/webstore/devconsole';
    static readonly Names = Schema.Struct({
        credential: Schema.String.annotate({ description: 'Environment variable holding the Chrome Web Store OAuth access token', default: 'CHROME_WEB_STORE_TOKEN' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('CHROME_WEB_STORE_TOKEN'))),
        publisher: Schema.String.annotate({ description: 'Environment variable holding the Chrome Web Store publisher ID', default: 'CHROME_WEB_STORE_PUBLISHER' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('CHROME_WEB_STORE_PUBLISHER'))),
    });
    static readonly connect = Effect.fnUntraced(function* (names: typeof WebStore.Names.Type) {
        const [stated, client] = yield* Effect.all([Config.option(Config.all({ token: Config.NonEmptyString(names.credential), publisher: Config.NonEmptyString(names.publisher) })), HttpClient.HttpClient]);
        return Option.map(
            stated,
            ({ token, publisher }) =>
                new WebStore({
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
        publish: HttpClientResponse.schemaBodyJson(Schema.Struct({ state: Schema.String, warningInfo: Schema.Struct({ warnings: Schema.Array(Schema.Struct({ description: Schema.String })) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ warnings: [] }))) })),
    };

    #item(item: string) {
        return `publishers/${encodeURIComponent(this.publisher)}/items/${encodeURIComponent(item)}`;
    }

    status(item: string) {
        return Effect.flatMap(this.client.get(`/v2/${this.#item(item)}:fetchStatus`), WebStore.#answer.status);
    }

    upload(item: string, archive: string) {
        return HttpClientRequest.bodyFile(HttpClientRequest.post(`/upload/v2/${this.#item(item)}:upload`), archive, { contentType: 'application/zip' }).pipe(
            Effect.flatMap((request) => this.client.execute(request)),
            Effect.flatMap(WebStore.#answer.upload),
            Effect.map(Struct.get('uploadState')),
            Effect.filterOrElse(
                (state) => state !== 'IN_PROGRESS',
                () => this.status(item).pipe(Effect.repeat({ schedule: Schedule.spaced('2 seconds').pipe(Schedule.upTo({ duration: '5 minutes' })), until: ({ lastAsyncUploadState }) => lastAsyncUploadState !== 'IN_PROGRESS' }), Effect.map(Struct.get('lastAsyncUploadState'))),
            ),
            Effect.filterOrFail(
                (state) => state === 'SUCCEEDED',
                (state) => ExtensionError.of({ _tag: 'Refused', detail: state ?? 'UNKNOWN' }, `${archive} upload`),
            ),
        );
    }

    publish(item: string) {
        return Effect.flatMap(this.client.post(`/v2/${this.#item(item)}:publish`), WebStore.#answer.publish).pipe(Effect.map(({ state, warningInfo }) => [state, ...warningInfo.warnings.map(Struct.get('description'))].join(', ')));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebStore };
