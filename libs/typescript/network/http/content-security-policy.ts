import { Array, Effect, Function, Match, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';

// --- [TYPES] ---------------------------------------------------------------------------

type Value = readonly string[] | boolean | string | undefined;

// --- [CONSTANTS] -----------------------------------------------------------------------

const nonceTargets = {
    script: { primary: 'script-src', candidates: ['script-src-elem', 'script-src'] },
    style: { primary: 'style-src', candidates: ['style-src-elem'] },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Sources = Schema.String.check(Schema.isPattern(/^[[!-~]--[;,]]+$/v)).pipe(Schema.Array, Schema.optionalKey);
const isSources = Schema.is(Schema.Array(Schema.String));
const Nonce = Schema.String.check(Schema.isPattern(/^[A-Za-z0-9+/_-]+={0,2}$/u)).pipe(Schema.brand('Nonce'));

class ContentSecurityPolicy extends Schema.Opaque<ContentSecurityPolicy>()(
    Schema.Struct({
        'default-src': Sources,
        'script-src': Sources,
        'script-src-elem': Sources,
        'script-src-attr': Sources,
        'style-src': Sources,
        'style-src-elem': Sources,
        'style-src-attr': Sources,
        'img-src': Sources,
        'font-src': Sources,
        'connect-src': Sources,
        'media-src': Sources,
        'object-src': Sources,
        'frame-src': Sources,
        'child-src': Sources,
        'worker-src': Sources,
        'manifest-src': Sources,
        'base-uri': Sources,
        'form-action': Sources,
        'frame-ancestors': Sources,
        'trusted-types': Sources,
        'require-trusted-types-for': Sources,
        sandbox: Schema.Union([Schema.Boolean, Schema.Array(Schema.String.check(Schema.isPattern(/^[a-z-]+$/u)))]).pipe(Schema.optionalKey),
        'upgrade-insecure-requests': Schema.Boolean.pipe(Schema.optionalKey),
        'report-to': Schema.String.check(Schema.isPattern(/^[A-Za-z0-9_!#$%&'*+.^`|~-]+$/u)).pipe(Schema.optionalKey),
    }),
) {
    // --- [NONCES]

    static readonly nonce = SecureRandom.SecureRandom.pipe(
        Effect.flatMap((random) => random.randomBytes(16)),
        Effect.map((bytes) => Nonce.make(bytes.toBase64())),
    );

    // --- [OPERATIONS]

    static readonly merge = (base: ContentSecurityPolicy, overrides: ContentSecurityPolicy): ContentSecurityPolicy => {
        const held: Record.ReadonlyRecord<string, Value> = { ...base };
        const extra: Record.ReadonlyRecord<string, Value> = { ...overrides };
        const merged: { readonly [K in keyof ContentSecurityPolicy as readonly string[] extends ContentSecurityPolicy[K] ? K : never]?: readonly string[] } = Record.filterMap(extra, (value, directive) =>
            isSources(value) && isSources(held[directive]) ? Result.succeed(sources(held[directive], value)) : Result.failVoid,
        );
        return ContentSecurityPolicy.make({ ...base, ...overrides, ...merged });
    };

    static readonly serialize = (policy: ContentSecurityPolicy, nonces: { readonly [K in keyof typeof nonceTargets]?: typeof Nonce.Type | undefined } = {}): string =>
        Record.collect(
            Struct.keys(nonceTargets).reduce<Record.ReadonlyRecord<string, Value>>(
                (held, kind) =>
                    Option.match(Option.fromUndefinedOr(nonces[kind]), {
                        onNone: () => held,
                        onSome: (nonce) => ({
                            ...held,
                            ...Record.fromIterableWith(
                                Array.match(
                                    nonceTargets[kind].candidates.filter((key) => isSources(held[key])),
                                    { onEmpty: () => nonceTargets[kind].candidates.slice(-1), onNonEmpty: Function.identity },
                                ),
                                (key) => [key, sources(Option.getOrElse(Array.findFirst([held[key], held[nonceTargets[kind].primary], held['default-src']], isSources), Array.empty), [`'nonce-${nonce}'`])],
                            ),
                        }),
                    }),
                { ...policy },
            ),
            (directive, value) =>
                Match.value(value).pipe(
                    Match.when(true, () => directive),
                    Match.when(Predicate.isString, (group) => `${directive} ${group}`),
                    Match.when(isSources, (tokens) =>
                        Array.match(sources(tokens, []), {
                            onEmpty: () => Match.value(directive).pipe(Match.when('sandbox', Function.constant(directive)), Match.when('require-trusted-types-for', Function.constUndefined), Match.orElse(Function.constant(`${directive} 'none'`))),
                            onNonEmpty: (listed) => `${directive} ${listed.join(' ')}`,
                        }),
                    ),
                    Match.orElse(Function.constUndefined),
                ),
        )
            .filter(Predicate.isNotUndefined)
            .join('; ');
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sources = (base: readonly string[], extra: readonly string[]): readonly string[] => (Array.isReadonlyArrayNonEmpty(extra) && extra.every((token) => String.toLowerCase(token) === "'none'") ? [] : Array.dedupe([...base, ...extra]).filter((token) => String.toLowerCase(token) !== "'none'"));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ContentSecurityPolicy };
