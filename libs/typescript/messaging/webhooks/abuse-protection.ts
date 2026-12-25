import type { EgressPolicy } from '@rasm/http/policy/egress';
import { Array, Cause, Data, Function, Option, Order, Result, String } from 'effect';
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

    readonly #origins = this.allowedOrigins === '*' ? undefined : new Set(this.allowedOrigins.map((origin) => Result.getOrThrow(AbuseProtection.parseOrigin(origin))));

    // --- [RECEIVING]

    admit(headers: Headers.Headers, required = this.requireOriginHeader ?? true): Result.Result<string, WebhookError> {
        const sent = Headers.get(headers, 'webhook-request-origin');
        const allowed = Option.flatMap(sent, (origin) => Result.getSuccess(AbuseProtection.parseOrigin(origin))).pipe(Option.filter((origin) => this.#origins?.has(origin) ?? true));
        return Option.isNone(sent) && !required ? Result.succeed('') : Result.fromOption(allowed, () => WebhookError.of({ _tag: 'DisallowedOrigin', origin: sent }, 'webhook-request-origin'));
    }

    grant(headers: Headers.Headers, methods: readonly string[]): Result.Result<Headers.Input, WebhookError> {
        return Result.gen(this, function* () {
            const origin = yield* this.admit(headers, true);
            yield* Result.transposeMapOption(Headers.get(headers, 'webhook-request-callback'), (callback) => {
                const target = Result.flatMap(Url.fromString(callback), (url): Result.Result<URL, unknown> => this.callbacks?.check(url) ?? Result.failVoid);
                return Result.mapError(target, () => WebhookError.of({ _tag: 'DisallowedCallback', callback }, 'webhook-request-callback'));
            });
            const ceilings = this.allowedRate === '*' ? [] : [...Option.toArray(Option.flatMap(Headers.get(headers, 'webhook-request-rate'), parseRate)), ...Array.fromNullishOr(this.allowedRate)];
            return { allow: methods.join(', '), 'webhook-allowed-origin': this.allowedOrigins === '*' ? '*' : origin, 'webhook-allowed-rate': Array.match(ceilings, { onEmpty: () => '*', onNonEmpty: (rates) => `${Array.min(rates, Order.Number)}` }) };
        });
    }

    // --- [SENDING]

    static readonly accept = (headers: Headers.Headers, { origin, rate }: { readonly origin: string; readonly rate?: number | undefined }): Result.Result<{ readonly allowedOrigin: string; readonly allowedRate: Option.Option<number>; readonly allow: Option.Option<readonly HttpMethod.HttpMethod[]> }, WebhookError> =>
        Result.gen(function* () {
            const allow = Option.map(Headers.get(headers, 'allow'), (methods) => methods.split(',').map(String.trim).filter(HttpMethod.isHttpMethod));
            yield* Result.transposeMapOption(allow, (methods) => Result.liftPredicate(methods, Array.contains<HttpMethod.HttpMethod>('POST'), () => WebhookError.of({ _tag: 'DisallowedMethod', allow: methods }, 'allow')));
            const answered = Headers.get(headers, 'webhook-allowed-origin');
            const allowedOrigin = yield* Result.fromOption(
                Option.filter(answered, (allowed) => allowed === '*' || Option.contains(Result.getSuccess(AbuseProtection.parseOrigin(allowed)), origin)),
                () => WebhookError.of({ _tag: 'DisallowedOrigin', origin: answered }, 'webhook-allowed-origin'),
            );
            const granted = Headers.get(headers, 'webhook-allowed-rate');
            const allowedRate = Option.flatMap(granted, parseRate);
            const isAnswered = Option.match(granted, { onNone: () => rate === undefined, onSome: (text) => text === '*' || Option.isSome(allowedRate) });
            return yield* isAnswered ? Result.succeed({ allowedOrigin: allowedOrigin === '*' ? '*' : origin, allowedRate, allow }) : Result.fail(WebhookError.of({ _tag: 'DisallowedRate' }, 'webhook-allowed-rate'));
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseRate = (text: string) => Option.liftPredicate(text, (digits) => /^[1-9]\d*$/v.test(digits)).pipe(Option.map(Number), Option.filter(Number.isSafeInteger));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AbuseProtection };
