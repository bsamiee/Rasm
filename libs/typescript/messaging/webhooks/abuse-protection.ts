import type { EgressPolicy } from '@rasm/http/policy/egress';
import { Array, Cause, Data, Function, Option, Order, Predicate, Result, String } from 'effect';
import { Headers, HttpMethod, Url } from 'effect/http';
import { Host } from 'effect/net';
import { WebhookError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

class AbuseProtection extends Data.Class<{ readonly allowedOrigins: '*' | Array.NonEmptyReadonlyArray<string>; readonly allowedRate?: '*' | number | undefined; readonly requireOriginHeader?: boolean | undefined; readonly callbacks?: EgressPolicy | undefined }> {
    static readonly parseOrigin = (text: string): Result.Result<string, Cause.IllegalArgumentError> =>
        Host.domainNameFromString(text.trim()).pipe(
            Result.map(Host.toRelative),
            Result.filterOrFail((domain) => domain !== '.', Function.constVoid),
            Result.mapError(() => new Cause.IllegalArgumentError(`origin ${text} is no domain name`)),
        );

    static readonly checkRate = (rate: number): Result.Result<number, Cause.IllegalArgumentError> =>
        Result.liftPredicate(
            rate,
            (requests) => Number.isSafeInteger(requests) && requests > 0,
            () => new Cause.IllegalArgumentError(`rate ${rate} is no whole number above zero`),
        );

    static readonly make = ({ allowedOrigins, allowedRate, ...options }: ConstructorParameters<typeof AbuseProtection>[0]): Result.Result<AbuseProtection, Cause.IllegalArgumentError> =>
        Result.gen(function* () {
            const origins = allowedOrigins === '*' ? allowedOrigins : yield* Result.all(Array.map(allowedOrigins, AbuseProtection.parseOrigin));
            const rate = Predicate.isNumber(allowedRate) ? yield* AbuseProtection.checkRate(allowedRate) : allowedRate;
            return new AbuseProtection({ ...options, allowedOrigins: origins, allowedRate: rate });
        });

    readonly #origins = this.allowedOrigins === '*' ? undefined : new Set(this.allowedOrigins);

    // --- [RECEIVING]

    admit(headers: Headers.Headers, required = this.requireOriginHeader ?? true): Result.Result<string, WebhookError> {
        const requestOrigin = Headers.get(headers, 'webhook-request-origin');
        const allowedOrigin = Option.flatMap(requestOrigin, (origin) => Result.getSuccess(AbuseProtection.parseOrigin(origin))).pipe(Option.filter((origin) => this.#origins?.has(origin) ?? true));
        return Option.isNone(requestOrigin) && !required ? Result.succeed('') : Result.fromOption(allowedOrigin, () => WebhookError.of({ _tag: 'DisallowedOrigin', origin: requestOrigin }, 'webhook-request-origin'));
    }

    grant(headers: Headers.Headers, methods: readonly string[]): Result.Result<Headers.Input, WebhookError> {
        return Result.gen(this, function* () {
            const origin = yield* this.admit(headers, true);
            yield* Result.transposeMapOption(Headers.get(headers, 'webhook-request-callback'), (callback) => {
                const target = Result.flatMap(Url.fromString(callback), (url): Result.Result<URL, unknown> => this.callbacks?.check(url) ?? Result.failVoid);
                return Result.mapError(target, () => WebhookError.of({ _tag: 'DisallowedCallback', callback }, 'webhook-request-callback'));
            });
            const rates = this.allowedRate === '*' ? [] : [...Option.toArray(Option.flatMap(Headers.get(headers, 'webhook-request-rate'), parseRate)), ...Array.fromNullishOr(this.allowedRate)];
            return { allow: methods.join(', '), 'webhook-allowed-origin': this.allowedOrigins === '*' ? '*' : origin, 'webhook-allowed-rate': Array.match(rates, { onEmpty: () => '*', onNonEmpty: (limits) => `${Array.min(limits, Order.Number)}` }) };
        });
    }

    // --- [SENDING]

    static readonly accept = (headers: Headers.Headers, { origin, rate }: { readonly origin: string; readonly rate?: number | undefined }): Result.Result<{ readonly allowedOrigin: string; readonly allowedRate: Option.Option<number>; readonly allow: Option.Option<readonly HttpMethod.HttpMethod[]> }, WebhookError> =>
        Result.gen(function* () {
            const allow = Option.map(Headers.get(headers, 'allow'), (methods) => methods.split(',').map(String.trim).filter(HttpMethod.isHttpMethod));
            yield* Result.transposeMapOption(allow, (methods) => Result.liftPredicate(methods, Array.contains<HttpMethod.HttpMethod>('POST'), () => WebhookError.of({ _tag: 'DisallowedMethod', allow: methods }, 'allow')));
            const allowedOriginHeader = Headers.get(headers, 'webhook-allowed-origin');
            const allowedOrigin = yield* Result.fromOption(
                Option.filter(allowedOriginHeader, (value) => value === '*' || Option.contains(Result.getSuccess(AbuseProtection.parseOrigin(value)), origin)),
                () => WebhookError.of({ _tag: 'DisallowedOrigin', origin: allowedOriginHeader }, 'webhook-allowed-origin'),
            );
            const allowedRateHeader = Headers.get(headers, 'webhook-allowed-rate');
            const allowedRate = Option.flatMap(allowedRateHeader, parseRate);
            const isRateAnswered = Option.match(allowedRateHeader, { onNone: () => rate === undefined, onSome: (text) => text === '*' || Option.isSome(allowedRate) });
            return yield* isRateAnswered ? Result.succeed({ allowedOrigin: allowedOrigin === '*' ? '*' : origin, allowedRate, allow }) : Result.fail(WebhookError.of({ _tag: 'DisallowedRate' }, 'webhook-allowed-rate'));
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseRate = (text: string) => Option.liftPredicate(text, (digits) => /^[1-9]\d*$/v.test(digits)).pipe(Option.map(Number), Option.filter(Number.isSafeInteger));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AbuseProtection };
