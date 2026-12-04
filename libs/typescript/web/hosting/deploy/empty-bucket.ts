import { runMain } from '@effect/platform-node/NodeRuntime';
import { Cause, Config, Duration, Effect, Option, Redacted, Schedule, Schema } from 'effect';
import { FetchHttpClient, HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACTIVE_STATUSES = new Set(['ENQUEUED', 'RUNNING']);

// --- [MODELS] --------------------------------------------------------------------------

const Job = Schema.Struct({
    success: Schema.Literal(true),
    result: Schema.Struct({ id: Schema.NonEmptyString, status: Schema.Literals(['ENQUEUED', 'RUNNING', 'COMPLETED', 'FAILED', 'CANCELLED']) }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const failStatusCode = Effect.fnUntraced(function* (reason: HttpClientError.StatusCodeError) {
    const body = yield* reason.response.text.pipe(
        Effect.timeoutOrElse({ duration: Duration.seconds(5), orElse: () => Effect.succeed('') }),
        Effect.orElseSucceed(() => ''),
    );
    return yield* new Cause.UnknownError(reason, `R2 jobs API returned HTTP ${reason.response.status}${body === '' ? '' : `: ${body}`}`);
});
const executeJobRequest = Effect.fnUntraced(function* (client: HttpClient.HttpClient, request: HttpClientRequest.HttpClientRequest) {
    const response = yield* client.execute(request).pipe(Effect.catchReason('HttpClientError', 'StatusCodeError', failStatusCode));
    return yield* HttpClientResponse.schemaBodyJson(Job)(response).pipe(Effect.timeout(Duration.seconds(30)));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        Effect.gen(function* () {
            const { account, token, bucket, jurisdiction } = yield* Config.all({
                account: Config.NonEmptyString('CLOUDFLARE_ACCOUNT_ID'),
                token: Config.Redacted('CLOUDFLARE_API_TOKEN'),
                bucket: Config.NonEmptyString('BUCKET'),
                jurisdiction: Config.option(Config.NonEmptyString('JURISDICTION')),
            });
            const baseUrl = `https://api.cloudflare.com/client/v4/accounts/${encodeURIComponent(account)}/r2/buckets/${encodeURIComponent(bucket)}`;
            const prepare = (request: HttpClientRequest.HttpClientRequest) => {
                const targeted = HttpClientRequest.prependUrl(request, baseUrl);
                const authed = HttpClientRequest.bearerToken(targeted, Redacted.value(token));
                return Option.match(jurisdiction, { onNone: () => authed, onSome: (value) => HttpClientRequest.setHeader(authed, 'cf-r2-jurisdiction', value) });
            };
            const baseClient = (yield* HttpClient.HttpClient).pipe(HttpClient.mapRequest(prepare), HttpClient.filterStatusOk, HttpClient.timeout(Duration.seconds(30)));
            const pollClient = HttpClient.retryTransient(baseClient, { schedule: Schedule.exponential(Duration.seconds(1)).pipe(Schedule.jittered), times: 5 });
            const { result: created } = yield* executeJobRequest(baseClient, HttpClientRequest.bodyJsonUnsafe(HttpClientRequest.post('/jobs'), { jobType: 'prefixDelete', prefix: '' }));
            const ended = ACTIVE_STATUSES.has(created.status)
                ? (yield* executeJobRequest(pollClient, HttpClientRequest.get(`/jobs/${encodeURIComponent(created.id)}`)).pipe(
                      Effect.repeat({ schedule: Schedule.spaced(Duration.seconds(2)), while: ({ result: { status } }) => ACTIVE_STATUSES.has(status) }),
                      Effect.timeoutOrElse({ duration: Duration.minutes(10), orElse: () => new Cause.TimeoutError(`R2 job ${created.id} emptying ${bucket} did not finish within 10 minutes`) }),
                  )).result
                : created;
            return yield* ended.status === 'COMPLETED' ? Effect.void : new Cause.UnknownError(ended, `R2 job ${ended.id} emptying ${bucket} ended ${ended.status}, inspect it in the Cloudflare dashboard`);
        }).pipe(Effect.provide(FetchHttpClient.layer)),
    );
}
