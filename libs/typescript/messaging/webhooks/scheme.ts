import { Array, Bytes, Cause, Data, DateTime, Effect, Function, Option, Record, Redacted, Result, Schema, SchemaGetter, Struct } from 'effect';
import { type CryptoError, Mac, Signature } from 'effect/crypto';
import { Base64, type EncodingError, Hex } from 'effect/encoding';
import { Headers } from 'effect/http';
import { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface KeySpec<out ESign = CryptoError.CryptoError | Cause.IllegalArgumentError, out R = Mac.Mac | Signature.Signature> {
    readonly label: string;
    readonly load: (bytes: Uint8Array) => Effect.Effect<{ readonly sign: (content: Uint8Array) => Effect.Effect<Uint8Array, ESign>; readonly verify: (signature: Uint8Array, content: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError> }, CryptoError.CryptoError, R>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();

// --- [MODELS] --------------------------------------------------------------------------

const epochSeconds = Schema.String.check(Schema.isPattern(/^\d+$/u)).pipe(Schema.decodeTo(Schema.FiniteFromString), Schema.decodeTo(Schema.DateTimeUtcFromMillis, { decode: SchemaGetter.transform((seconds) => seconds * 1000), encode: SchemaGetter.forbiddenEncoding }));

class Scheme<out ESecret = EncodingError.EncodingError, out ESign = CryptoError.CryptoError | Cause.IllegalArgumentError, out R = Mac.Mac | Signature.Signature> extends Data.Class<{
    readonly signatureHeader: string;
    readonly id: { readonly header: string; readonly signed: boolean } | undefined;
    readonly timestamp: Data.TaggedEnum<{ Header: { readonly name: string }; Entry: { readonly name: string } }> | undefined;
    readonly separator: string;
    readonly valueSeparator: string;
    readonly encoding: Pick<typeof Hex, 'decode' | 'encode'>;
    readonly decodeSecret: (secret: string) => Result.Result<Uint8Array, ESecret>;
    readonly defaultKey: KeySpec<ESign, R>;
    readonly prefixedKeys: Readonly<Record<string, KeySpec<ESign, R>>>;
}> {
    // --- [KEYS]

    static #loadSymmetric(algorithm: Mac.Algorithm) {
        return Effect.fnUntraced(function* (bytes: Uint8Array) {
            const [mac, key] = yield* Effect.all([Mac.Mac, Mac.key(algorithm, bytes)]);
            return { sign: (content: Uint8Array) => mac.sign(key, content), verify: (signature: Uint8Array, content: Uint8Array) => mac.verify(key, signature, content) };
        });
    }
    static readonly #symmetric = Function.memoize(Scheme.#loadSymmetric);
    static readonly #ed25519Private = Effect.fnUntraced(function* (bytes: Uint8Array) {
        const [signer, key] = yield* Effect.all([Signature.Signature, Signature.privateKey(Signature.ed25519, bytes)]);
        const publicKey = yield* signer.publicKeyOf(key);
        return { sign: (content: Uint8Array) => signer.sign(key, content), verify: (signature: Uint8Array, content: Uint8Array) => signer.verify(publicKey, signature, content) };
    });
    static readonly #ed25519Public = Effect.fnUntraced(function* (bytes: Uint8Array) {
        const [signer, key] = yield* Effect.all([Signature.Signature, Signature.publicKey(Signature.ed25519, bytes)]);
        return { sign: () => new Cause.IllegalArgumentError('public key: verifies alone, sign with a shared secret or private key'), verify: (signature: Uint8Array, content: Uint8Array) => signer.verify(key, signature, content) };
    });
    static readonly #standardSymmetric: KeySpec<CryptoError.CryptoError, Mac.Mac> = { label: 'v1', load: Scheme.#symmetric(Mac.hmacSha256) };
    static readonly #decodeUtf8 = (secret: string) => Result.succeed(encoder.encode(secret));

    loadKey(secret: Redacted.Redacted) {
        return Effect.gen({ self: this }, function* () {
            const text = Redacted.value(secret);
            const [raw, spec] = Array.findFirst(Record.toEntries(this.prefixedKeys), ([prefix]) => text.startsWith(prefix)).pipe(Option.match({ onNone: () => [text, this.defaultKey] as const, onSome: ([prefix, entry]) => [text.slice(prefix.length), entry] as const }));
            const loaded = yield* spec.load(yield* Effect.fromResult(this.decodeSecret(raw)));
            return { label: spec.label, ...loaded };
        });
    }

    // --- [PRESETS]

    static readonly Timestamp = Data.taggedEnum<NonNullable<Scheme['timestamp']>>();
    static readonly prefixed = (prefix: string) =>
        new Scheme<EncodingError.EncodingError, CryptoError.CryptoError | Cause.IllegalArgumentError, Mac.Mac | Signature.Signature>({
            signatureHeader: `${prefix}-signature`,
            id: { header: `${prefix}-id`, signed: true },
            timestamp: Scheme.Timestamp.Header({ name: `${prefix}-timestamp` }),
            separator: ' ',
            valueSeparator: ',',
            encoding: Base64,
            decodeSecret: Base64.decode,
            defaultKey: Scheme.#standardSymmetric,
            prefixedKeys: { whsec_: Scheme.#standardSymmetric, whsk_: { label: 'v1a', load: Scheme.#ed25519Private }, whpk_: { label: 'v1a', load: Scheme.#ed25519Public } },
        });
    static readonly keyed = (signatureHeader: string, label: string, options: { readonly timestamp?: string; readonly idHeader?: string; readonly algorithm?: Mac.Algorithm } = {}) =>
        new Scheme({
            signatureHeader,
            id: options.idHeader === undefined ? undefined : { header: options.idHeader, signed: false },
            timestamp: options.timestamp === undefined ? undefined : Scheme.Timestamp.Entry({ name: options.timestamp }),
            separator: ',',
            valueSeparator: '=',
            encoding: Hex,
            decodeSecret: Scheme.#decodeUtf8,
            defaultKey: { label, load: Scheme.#symmetric(options.algorithm ?? Mac.hmacSha256) },
            prefixedKeys: {},
        });
    static readonly standard = Scheme.prefixed('webhook');
    static readonly svix = Scheme.prefixed('svix');
    static readonly tailscale = Scheme.keyed('tailscale-webhook-signature', 'v1', { timestamp: 't' });
    static readonly stripe = Scheme.keyed('stripe-signature', 'v1', { timestamp: 't' });
    static readonly github = Scheme.keyed('x-hub-signature-256', 'sha256', { idHeader: 'x-github-delivery' });

    // --- [WIRE]

    signingInput(id: string, timestamp: DateTime.Utc, body: Uint8Array) {
        const parts = [...(this.id?.signed === true ? [id] : []), ...(this.timestamp === undefined ? [] : [`${DateTime.toEpochSeconds(timestamp)}`])];
        return encodeSigningInput(parts, body);
    }

    parse(headers: Headers.Headers, body: Uint8Array) {
        const rawHeader = requireHeader(this.signatureHeader, Headers.get(headers, this.signatureHeader));
        if (Result.isFailure(rawHeader)) {
            return Result.fail(rawHeader.failure);
        }
        const entries = Array.filterMap(rawHeader.success.split(this.separator), (part) => {
            const split = part.indexOf(this.valueSeparator);
            return split === -1 ? Result.failVoid : Result.succeed([part.slice(0, split), part.slice(split + this.valueSeparator.length)] as const);
        });
        const timestampSource = Option.map(
            Option.fromUndefinedOr(this.timestamp),
            Scheme.Timestamp.$match({
                Header: ({ name }) => ({ subject: name, entry: undefined, value: Headers.get(headers, name) }),
                Entry: ({ name }) => ({ subject: this.signatureHeader, entry: name, value: Option.fromUndefinedOr(entries.findLast(([label]) => label === name)?.[1]) }),
            }),
        );
        const timestampEntry = timestampSource.pipe(Option.map(Struct.get('entry')), Option.getOrUndefined);
        const timestampSubject = timestampSource.pipe(
            Option.map(Struct.get('subject')),
            Option.getOrElse(() => this.signatureHeader),
        );
        const signatures = Array.filterMap(entries, ([label, value]) => (label === timestampEntry ? Result.failVoid : Result.mapBoth(this.encoding.decode(value), { onSuccess: (bytes) => ({ label, bytes }), onFailure: Function.constVoid })));
        return Result.gen(this, function* () {
            const signedId = yield* Result.transposeMapOption(
                Option.filter(Option.fromUndefinedOr(this.id), ({ signed }) => signed),
                ({ header }) => requireHeader(header, Headers.get(headers, header)),
            );
            const rawTimestamp = yield* Result.transposeMapOption(timestampSource, ({ subject, value }) => requireHeader(subject, value));
            const timestamp = yield* Result.transposeMapOption(rawTimestamp, (raw) => Result.mapError(Schema.decodeResult(epochSeconds)(raw), WebhookError.of({ _tag: 'Unsigned' }, timestampSubject)));
            const content = encodeSigningInput([...Option.toArray(signedId), ...Option.toArray(rawTimestamp)], body);
            return { id: signedId, timestamp, content, signatures };
        });
    }

    formatHeaders(id: string, timestamp: DateTime.Utc, signatures: readonly { readonly label: string; readonly bytes: Uint8Array }[]) {
        const [inline, extra] = Option.match(Option.fromUndefinedOr(this.timestamp), {
            onNone: () => [[], []] as const,
            onSome: Scheme.Timestamp.$match({
                Header: ({ name }) => [[], [[name, `${DateTime.toEpochSeconds(timestamp)}`] as const]] as const,
                Entry: ({ name }) => [[`${name}${this.valueSeparator}${DateTime.toEpochSeconds(timestamp)}`], []] as const,
            }),
        });
        const entries = [...inline, ...signatures.map(({ label, bytes }) => `${label}${this.valueSeparator}${this.encoding.encode(bytes)}`)];
        return Headers.fromInput([...(this.id === undefined ? [] : [[this.id.header, id] as const]), ...extra, [this.signatureHeader, entries.join(this.separator)]]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const requireHeader = (name: string, value: Option.Option<string>) => Result.fromOption(value, WebhookError.of({ _tag: 'Unsigned' }, name));
const encodeSigningInput = (parts: readonly string[], body: Uint8Array) => (Array.isReadonlyArrayNonEmpty(parts) ? Bytes.concat([encoder.encode(`${parts.join('.')}.`), body]) : body);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scheme };
