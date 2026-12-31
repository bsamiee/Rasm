import { HttpError } from '@rasm/http/errors';
import { bodyBytes } from '@rasm/http/message/body-bytes';
import { Array, Cause, Effect, Equivalence, Order, Predicate, Record, type Redacted, Result, String } from 'effect';
import { Digest, Mac } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers, HttpBody, HttpClientRequest, HttpMethod, HttpServerRequest, UrlParams } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';
import { SigningKey } from '#/signing/key';
import type { SignatureScheme } from '#/signing/signature-scheme';

// --- [VALUES] --------------------------------------------------------------------------

const SIGNATURE_HEADER = 'x-twilio-signature';
const SETTINGS_HEADER = 'x-twilio-webhooks-signature-settings';

const algorithms = { HMAC_SHA1: Mac.hmacSha1, HMAC_SHA256: Mac.hmacSha256 } as const;
const defaultPorts: Record.ReadonlyRecord<string, string> = { 'http:': '80', 'https:': '443' };
const { contentType } = HttpBody.urlParams(UrlParams.empty);

const encoder = new TextEncoder();
const decoder = new TextDecoder(undefined, { fatal: true, ignoreBOM: true });

// --- [TYPES] ---------------------------------------------------------------------------

type Secret = Redacted.Redacted<string> | Mac.Key;
type NamedSecret = Secret | { readonly keyid?: string | undefined; readonly algorithm?: keyof typeof algorithms | undefined; readonly key: Secret };

// --- [OPERATIONS] ----------------------------------------------------------------------

const TwilioScheme: SignatureScheme<NamedSecret, Mac.Mac | Digest.Digest> = {
    loadSigner: (secrets) =>
        Effect.map(Effect.all([loadKeys(secrets), Digest.Digest, Mac.Mac]), ([[{ keyid, algorithm, key }], digest, mac]) => {
            const settings = keyid === undefined && algorithm === 'HMAC_SHA1' ? undefined : [...Array.fromNullishOr(keyid).map((id) => `key=${id}`), `algorithm=${algorithm}`].join(',');
            return {
                sign: Effect.fnUntraced(
                    function* (request: HttpClientRequest.HttpClientRequest) {
                        const url = yield* request.pipe(
                            HttpClientRequest.removeHash,
                            HttpClientRequest.toUrl,
                            Effect.fromOption(() => new Cause.IllegalArgumentError(`${request.url} is no absolute URL to sign`)),
                        );
                        const parameters = yield* signedParameters(digest, { method: request.method, url, headers: request.headers, body: yield* bodyBytes(request.body) });
                        const signature = yield* mac.sign(key, encoder.encode(`${url.href}${parameters}`));
                        return HttpClientRequest.setHeaders(request, { [SIGNATURE_HEADER]: Base64.encode(signature), [SETTINGS_HEADER]: settings });
                    },
                    Effect.catchTag('HttpError', ({ message }) => new Cause.IllegalArgumentError(message)),
                ),
            };
        }),
    loadVerifier: (secrets) =>
        Effect.map(Effect.all([loadKeys(secrets), Digest.Digest, Mac.Mac]), ([keys, digest, mac]) => ({
            verify: Effect.fnUntraced(function* (request: HttpServerRequest.HttpServerRequest) {
                const mismatch = () => HttpError.of({ _tag: 'Mismatch' }, SIGNATURE_HEADER);
                const header = yield* Effect.fromOption(Headers.get(request.headers, SIGNATURE_HEADER), () => HttpError.of({ _tag: 'Unsigned' }, SIGNATURE_HEADER));
                const signature = yield* Effect.mapError(Effect.fromResult(Base64.decode(header)), mismatch);
                const settings: Record.ReadonlyRecord<string, string | undefined> = Record.fromEntries(
                    (request.headers[SETTINGS_HEADER] ?? '')
                        .split(',')
                        .map((entry) => entry.split('=', 2).map(String.trim))
                        .filter(Predicate.isTupleOf(2)),
                );
                const algorithmName = (settings['algorithm'] ?? 'HMAC_SHA1').toUpperCase();
                const url = yield* Effect.fromOption(HttpServerRequest.toURL(request.modify({ url: request.originalUrl })), () => HttpError.of({ _tag: 'Unsigned' }, 'url'));
                const parameters = yield* signedParameters(digest, { method: request.method, url, headers: request.headers, body: new Uint8Array(yield* request.arrayBuffer) });
                const candidateKeys = keys.filter(({ keyid, algorithm }) => algorithm === algorithmName && (keyid === undefined || keyid === settings['key']));
                const contents = signedAddresses(url, request.originalUrl).map((address) => encoder.encode(`${address}${parameters}`));
                const [, signedContent] = yield* Effect.flatMap(
                    Effect.findFirst(Array.cartesian(candidateKeys, contents), ([{ key }, content]) => mac.verify(key, signature, content)),
                    Effect.fromOption(mismatch),
                );
                return { parameters: {}, signedContent, unsignedId: request.headers['i-twilio-idempotency-token'] };
            }),
        })),
};

const loadKeys = (secrets: Array.NonEmptyReadonlyArray<NamedSecret>) =>
    Effect.forEach(secrets, (secret) => {
        const { keyid, algorithm, key } = Predicate.hasProperty(secret, 'key') ? secret : { keyid: undefined, algorithm: undefined, key: secret };
        const names = Record.keys(algorithms).filter((name) => (algorithm ?? name) === name && (!Mac.isKey(key) || key.algorithm.name === algorithms[name].name));
        return Array.match(names, { onEmpty: () => Effect.fail(SigningKey.invalidKeyError(`expected ${algorithm ?? Record.keys(algorithms).join(' or ')} key`)), onNonEmpty: Effect.forEach((name) => Effect.map(SigningKey.macKey(algorithms[name], key), (macKey) => ({ keyid, algorithm: name, key: macKey }))) });
    }).pipe(Effect.map(Array.flatten));

const signedAddresses = (url: URL, originalUrl: string): readonly string[] => {
    const { protocol, hostname, port, pathname, search, searchParams } = url;
    const requestTarget = originalUrl.replace(/^[a-z][\d+\-.a-z]*:\/\/[^#\/?]*/iv, '');
    const encodedQuery = Array.fromIterable(searchParams)
        .map((pair) => pair.map(encodeURIComponent).join('='))
        .join('&');
    const targets = Array.dedupe([requestTarget, `${pathname}${search}`, `${pathname}${search.replaceAll('%27', "'")}`, `${pathname}${search === '' ? '' : `?${encodedQuery}`}`]);
    return targets.flatMap((target) => ['', `:${port || defaultPorts[protocol]}`].map((suffix) => `${protocol}//${hostname}${suffix}${target}`));
};

const signedParameters = (digest: Digest.Digest['Service'], { method, url, headers, body }: { readonly method: string; readonly url: URL; readonly headers: Headers.Headers; readonly body: Uint8Array }) => {
    const isForm = MIMEType.parse(headers['content-type'] ?? '')?.essence === contentType;
    const isBodyless = !HttpMethod.hasBody(method) && body.length === 0 && !url.searchParams.has('bodySHA256');
    return isForm ? formParameters(body) : Effect.as(isBodyless ? Effect.void : checkBodyDigest(digest, url, body), '');
};

const formParameters = (body: Uint8Array) =>
    Effect.try({
        try: () => {
            const text = decoder.decode(body);
            const fields = Array.sort(new URLSearchParams(text.startsWith('?') ? `%3F${text.slice(1)}` : text), Order.Tuple([Order.String, Order.String]));
            return Array.dedupeAdjacentWith(fields, Equivalence.Tuple([Equivalence.String, Equivalence.String]))
                .flat()
                .join('');
        },
        catch: () => HttpError.of({ _tag: 'Mismatch' }, 'body'),
    });

const checkBodyDigest = (digest: Digest.Digest['Service'], url: URL, body: Uint8Array) => {
    const mismatch = () => HttpError.of({ _tag: 'Mismatch' }, 'bodySHA256');
    return Result.gen(function* () {
        const bodyDigests = yield* Result.liftPredicate(url.searchParams.getAll('bodySHA256'), Array.some(String.isNonEmpty), () => HttpError.of({ _tag: 'Unsigned' }, 'bodySHA256'));
        const [hex] = yield* Result.liftPredicate(bodyDigests, Predicate.isTupleOf(1), mismatch);
        return yield* Result.mapError(Hex.decode(hex), mismatch);
    }).pipe(
        Effect.fromResult,
        Effect.flatMap((expected) => Effect.filterOrFail(digest.digest(Digest.sha256, body), (actual) => Mac.timingSafeEqual(actual, expected), mismatch)),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TwilioScheme };
