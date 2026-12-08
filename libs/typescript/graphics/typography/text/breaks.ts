import { Array, Data, Effect, Equal, Match, Option, Order, pipe, Schema, Struct } from 'effect';
import { LineBreak, LineBreakStrictness, LineBreakWordOption, LineSegmenter, Locale, LocaleFallbacker, LocaleFallbackPriority } from 'icu';
import type { ParagraphStyle } from '#/style/paragraph';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Break = Data.TaggedEnum<{
    Mandatory: { readonly offset: number };
    Opportunity: { readonly offset: number };
    Hyphenation: { readonly offset: number; readonly explicit: boolean };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOFT_HYPHEN = '­';
const WORDS = /\p{L}[\p{L}\p{M}\p{Default_Ignorable_Code_Point}]*/gu;
const MANDATORY = new Set([LineBreak.MandatoryBreak, LineBreak.CarriageReturn, LineBreak.LineFeed, LineBreak.NextLine]);
const FALLBACK = new LocaleFallbacker().forConfig({ priority: LocaleFallbackPriority.Language });
const APPLIED = {
    strictness: { Loose: true, Normal: true, Strict: true, Anywhere: false },
    words: { Normal: true, BreakAll: false, KeepAll: true },
} as const satisfies { readonly [K in keyof ParagraphStyle['lineBreak']]: Record<ParagraphStyle['lineBreak'][K], boolean> };
const HYPHENS = {
    none: { soft: false, patterns: false },
    manual: { soft: true, patterns: false },
    auto: { soft: true, patterns: true },
} as const satisfies Record<ParagraphStyle['hyphens'], { readonly soft: boolean; readonly patterns: boolean }>;
const HYPHENATES = { block: false, clustered: false, cursive: false, other: true } as const satisfies Record<ScriptRun['spacing'], boolean>;
const HYPHENATORS = {
    ca: () => import('justif/hyphenate/ca').then(({ hyphenateCa }) => hyphenateCa),
    da: () => import('justif/hyphenate/da').then(({ hyphenateDa }) => hyphenateDa),
    de: () => import('justif/hyphenate/de').then(({ hyphenateDe }) => hyphenateDe),
    el: () => import('justif/hyphenate/el').then(({ hyphenateEl }) => hyphenateEl),
    'en-GB': () => import('justif/hyphenate/en-gb').then(({ hyphenateEnGB }) => hyphenateEnGB),
    'en-US': () => import('justif/hyphenate/en-us').then(({ hyphenateEnUS }) => hyphenateEnUS),
    es: () => import('justif/hyphenate/es').then(({ hyphenateEs }) => hyphenateEs),
    fi: () => import('justif/hyphenate/fi').then(({ hyphenateFi }) => hyphenateFi),
    fr: () => import('justif/hyphenate/fr').then(({ hyphenateFr }) => hyphenateFr),
    hr: () => import('justif/hyphenate/hr').then(({ hyphenateHr }) => hyphenateHr),
    hu: () => import('justif/hyphenate/hu').then(({ hyphenateHu }) => hyphenateHu),
    it: () => import('justif/hyphenate/it').then(({ hyphenateIt }) => hyphenateIt),
    nb: () => import('justif/hyphenate/nb').then(({ hyphenateNb }) => hyphenateNb),
    nl: () => import('justif/hyphenate/nl').then(({ hyphenateNl }) => hyphenateNl),
    nn: () => import('justif/hyphenate/nn').then(({ hyphenateNn }) => hyphenateNn),
    pl: () => import('justif/hyphenate/pl').then(({ hyphenatePl }) => hyphenatePl),
    pt: () => import('justif/hyphenate/pt').then(({ hyphenatePt }) => hyphenatePt),
    ru: () => import('justif/hyphenate/ru').then(({ hyphenateRu }) => hyphenateRu),
    sk: () => import('justif/hyphenate/sk').then(({ hyphenateSk }) => hyphenateSk),
    sl: () => import('justif/hyphenate/sl').then(({ hyphenateSl }) => hyphenateSl),
    sv: () => import('justif/hyphenate/sv').then(({ hyphenateSv }) => hyphenateSv),
    tr: () => import('justif/hyphenate/tr').then(({ hyphenateTr }) => hyphenateTr),
    uk: () => import('justif/hyphenate/uk').then(({ hyphenateUk }) => hyphenateUk),
};

// --- [MODELS] --------------------------------------------------------------------------

const Break = Data.taggedEnum<Break>();
const Hyphenated = Schema.Literals(Struct.keys(HYPHENATORS));

class Breaks extends Data.Class<{ readonly text: string; readonly breaks: readonly Break[] }> {
    static readonly Break = Break;
    static readonly of = Effect.fn('Breaks.of')(function* (text: string, style: Pick<ParagraphStyle, 'lineBreak' | 'hyphens'>, languages: readonly { readonly span: Span; readonly language: Option.Option<string> }[]) {
        const spans = languages.map(({ span, language }) => ({
            span,
            language,
            key: pipe(
                language,
                Option.filter(() => HYPHENS[style.hyphens].patterns),
                Option.flatMap((tag) =>
                    Option.fromUndefinedOr(
                        [tag, new Intl.Locale(tag).maximize().baseName]
                            .values()
                            .flatMap((each) => Iterator.from(FALLBACK.fallbackForLocale(Locale.fromString(each))))
                            .map((locale) => locale.toString())
                            .find(Schema.is(Hyphenated)),
                    ),
                ),
            ),
        }));
        const spanAt = (offset: number) => Array.findFirst(spans, ({ span }) => span.contains(offset));
        const runs = ScriptRun.of(text).filter(({ spacing }) => APPLIED.strictness[style.lineBreak.strictness] && APPLIED.words[style.lineBreak.words] && HYPHENATES[spacing]);
        const options = { strictness: LineBreakStrictness[style.lineBreak.strictness], wordOption: LineBreakWordOption[style.lineBreak.words] };
        const opportunities = Array.dedupeWith([Option.none<string>(), ...languages.map(Struct.get('language'))], Equal.equals)
            .flatMap((language) =>
                Array.unfold(LineSegmenter.autoWithOptions(Option.getOrNull(Option.map(language, (tag) => Locale.fromString(tag))), options).segment(text), (iterator) =>
                    Option.map(
                        Option.liftPredicate(iterator.next(), (offset) => offset >= 0),
                        (offset) => [offset, iterator] as const,
                    ),
                ).filter((offset) => offset > 0 && Equal.equals(Option.flatMap(spanAt(offset - 1), Struct.get('language')), language)),
            )
            .toSorted(Order.Number)
            .flatMap((offset) =>
                Match.value({
                    mandatory: offset === text.length || MANDATORY.has(LineBreak.forChar(text.charCodeAt(offset - 1))),
                    soft: text[offset - 1] === SOFT_HYPHEN && runs.some(({ span }) => span.contains(offset - 1)),
                }).pipe(
                    Match.withReturnType<readonly Break[]>(),
                    Match.when({ mandatory: true }, () => [Break.Mandatory({ offset })]),
                    Match.when({ soft: true }, () => (HYPHENS[style.hyphens].soft ? [Break.Hyphenation({ offset, explicit: true })] : [])),
                    Match.orElse(() => [Break.Opportunity({ offset })]),
                ),
            );
        const words = runs
            .flatMap(({ span }) =>
                span
                    .slice(text)
                    .matchAll(WORDS)
                    .map(({ 0: word, index }) => ({ start: span.start + index, word }))
                    .toArray(),
            )
            .filter(({ word }) => !word.includes(SOFT_HYPHEN))
            .flatMap((word) =>
                pipe(
                    spanAt(word.start),
                    Option.flatMap(Struct.get('key')),
                    Option.map((key) => ({ ...word, key })),
                    Option.toArray,
                ),
            );
        const hyphenators = yield* Effect.forEach(Array.dedupe(words.map(Struct.get('key'))), (key) => Effect.map(Effect.promise(HYPHENATORS[key]), (hyphenate) => ({ key, hyphenate })), { concurrency: 'unbounded' });
        const points = hyphenators.flatMap(({ key, hyphenate }) =>
            words
                .filter((word) => word.key === key)
                .flatMap(({ start, word }) => {
                    const graphemes = Span.graphemes(word).map((grapheme) => ({ end: grapheme.end, composed: grapheme.slice(word).normalize('NFC') }));
                    const [, ends] = Array.mapAccum(graphemes, 0, (at, { end, composed }) => {
                        const next = at + composed.length;
                        return [next, [next, end] as const] as const;
                    });
                    const [, starts] = Array.mapAccum(hyphenate(graphemes.map(Struct.get('composed')).join('')), 0, (at, fragment) => [at + fragment.length, at] as const);
                    const source = new Map(ends);
                    return starts.flatMap((at) => Option.toArray(Option.fromUndefinedOr(source.get(at)))).map((end) => Break.Hyphenation({ offset: start + end, explicit: false }));
                }),
        );
        return new Breaks({
            text,
            breaks: Array.sort(
                [...opportunities, ...points],
                Order.mapInput(Order.Number, ({ offset }: Break) => offset),
            ),
        });
    });

    within(span: Span) {
        return this.breaks.filter(({ offset }) => span.start < offset && offset <= span.end);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Breaks };
