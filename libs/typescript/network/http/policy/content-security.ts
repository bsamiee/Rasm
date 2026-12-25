import { Array, Function, Match, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const NONCE_TARGETS = { script: { candidates: ['script-src-elem', 'script-src'], inherited: ['default-src'] }, style: { candidates: ['style-src-elem'], inherited: ['style-src', 'default-src'] } } as const;
const emptyDirectives: Record.ReadonlyRecord<string, string | readonly string[]> = { sandbox: 'sandbox', 'require-trusted-types-for': [] };

// --- [TYPES] ---------------------------------------------------------------------------

const Sources = Schema.String.check(Schema.isPattern(/^[[!-~]--[,;]]+$/v)).pipe(Schema.Array, Schema.optionalKey);

class ContentSecurityPolicy extends Schema.Opaque<ContentSecurityPolicy>()(
    Schema.Struct({
        ...Struct.Record(
            [
                'default-src',
                'script-src',
                'script-src-elem',
                'script-src-attr',
                'style-src',
                'style-src-elem',
                'style-src-attr',
                'img-src',
                'font-src',
                'connect-src',
                'media-src',
                'object-src',
                'frame-src',
                'child-src',
                'worker-src',
                'manifest-src',
                'base-uri',
                'form-action',
                'frame-ancestors',
                'trusted-types',
                'require-trusted-types-for',
            ],
            Sources,
        ),
        sandbox: Schema.Union([Schema.Boolean, Schema.Array(Schema.String.check(Schema.isPattern(/^[\-a-z]+$/v)))]).pipe(Schema.optionalKey),
        'upgrade-insecure-requests': Schema.Boolean.pipe(Schema.optionalKey),
        'report-to': Schema.String.check(Schema.isPattern(/^[\w!#$%&'*+\-.^`\|~]+$/v)).pipe(Schema.optionalKey),
    }),
) {
    static readonly Nonce = Schema.String.check(Schema.isPattern(/^[\w+\-\/]+={0,2}$/v)).pipe(Schema.brand('Nonce'));

    static readonly merge = (base: ContentSecurityPolicy, overrides: ContentSecurityPolicy): ContentSecurityPolicy => ({
        ...base,
        ...Record.fromIterableWith(Struct.keys(overrides), (directive) => [directive, Predicate.isObjectKeyword(base[directive]) && Predicate.isObjectKeyword(overrides[directive]) ? mergeSources(base[directive], overrides[directive]) : overrides[directive]]),
    });

    static readonly format = (policy: ContentSecurityPolicy, nonces: { readonly [K in keyof typeof NONCE_TARGETS]?: typeof ContentSecurityPolicy.Nonce.Type | undefined } = {}): string => {
        const directives = {
            ...policy,
            ...Record.fromEntries(
                Struct.keys(NONCE_TARGETS).flatMap((kind) => {
                    const { candidates, inherited } = NONCE_TARGETS[kind];
                    const targetDirectives = Array.match(
                        candidates.filter((directive) => policy[directive] !== undefined),
                        { onEmpty: () => candidates.slice(-1), onNonEmpty: Function.identity },
                    );
                    return Array.fromNullishOr(nonces[kind]).flatMap((nonce) => targetDirectives.map((directive) => [directive, mergeSources(policy[directive] ?? inherited.map((source) => policy[source]).find(Predicate.isNotUndefined) ?? [], [`'nonce-${nonce}'`])] as const));
                }),
            ),
        };
        return Struct.keys(directives)
            .flatMap((directive) =>
                Match.value(directives[directive]).pipe(
                    Match.when(true, () => directive),
                    Match.whenOr(false, undefined, () => []),
                    Match.when(Match.string, (group) => `${directive} ${group}`),
                    Match.orElse((sources) => Array.match(mergeSources(sources, []), { onEmpty: () => emptyDirectives[directive] ?? `${directive} 'none'`, onNonEmpty: (nonEmptySources) => [directive, ...nonEmptySources].join(' ') })),
                ),
            )
            .join('; ');
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isNone = (source: string) => String.toLowerCase(source) === "'none'";

const mergeSources = (base: readonly string[], extra: readonly string[]): readonly string[] => (Array.isReadonlyArrayNonEmpty(extra) && extra.every(isNone) ? [] : Array.dedupe([...base, ...extra]).filter(Predicate.not(isNone)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ContentSecurityPolicy };
