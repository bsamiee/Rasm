import { languages } from '@rasm/hyphenation';
import { Array, Data, Effect, Equal, Function, Match, Option, Order, pipe, Schema, Struct } from 'effect';
import { LineBreak, LineBreakStrictness, LineBreakWordOption, LineSegmenter, Locale, LocaleFallbacker, LocaleFallbackPriority } from 'icu';
import { createHyphenator } from 'justif/hyphenate/liang';
import type { ParagraphStyle } from '#/style/paragraph';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Break = Data.TaggedEnum<{
    Mandatory: { readonly offset: number };
    Opportunity: { readonly offset: number };
    Hyphenation: { readonly offset: number; readonly explicit: boolean };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOFT_HYPHEN = '­';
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
const HYPHENATOR = Function.memoize(createHyphenator);

// --- [MODELS] --------------------------------------------------------------------------

const Break = Data.taggedEnum<Break>();
const Hyphenated = Schema.Literals(Struct.keys(languages));

class Breaks extends Data.Class<{ readonly text: string; readonly breaks: readonly Break[] }> {
    static readonly Break = Break;
    static readonly of = Effect.fn('Breaks.of')(function* (text: string, style: Pick<ParagraphStyle, 'lineBreak' | 'hyphens'>, spans: readonly { readonly span: Span; readonly language: Option.Option<string> }[]) {
        const keyed = spans.map(({ span, language }) => ({
            span,
            language,
            key: pipe(
                language,
                Option.filter(() => HYPHENS[style.hyphens].patterns),
                Option.flatMap((tag) => {
                    const locale = new Intl.Locale(tag);
                    const maximized = locale.maximize();
                    return Array.findFirst(
                        [
                            locale.toString(),
                            ...[tag, maximized.baseName].flatMap((each) =>
                                Iterator.from(FALLBACK.fallbackForLocale(Locale.fromString(each)))
                                    .map((fallback) => fallback.toString())
                                    .toArray(),
                            ),
                            ...Option.fromUndefinedOr(maximized.script).pipe(
                                Option.map((script) => new Intl.Locale('mul', { script }).toString()),
                                Option.toArray,
                            ),
                        ],
                        Schema.is(Hyphenated),
                    );
                }),
            ),
        }));
        const spanAt = (offset: number) => Array.findFirst(keyed, ({ span }) => span.contains(offset));
        const runs = ScriptRun.of(text).filter(({ spacing }) => APPLIED.strictness[style.lineBreak.strictness] && APPLIED.words[style.lineBreak.words] && HYPHENATES[spacing]);
        const options = { strictness: LineBreakStrictness[style.lineBreak.strictness], wordOption: LineBreakWordOption[style.lineBreak.words] };
        const opportunities = Array.dedupeWith([Option.none<string>(), ...spans.map(Struct.get('language'))], Equal.equals)
            .flatMap((language) =>
                Array.unfold(LineSegmenter.autoWithOptions(language.pipe(Option.map(Locale.fromString), Option.getOrNull), options).segment(text), (iterator) =>
                    Option.map(
                        Option.liftPredicate(iterator.next(), (offset) => offset >= 0),
                        (offset) => [offset, iterator] as const,
                    ),
                ).filter((offset) => offset > 0 && Equal.equals(spanAt(offset - 1).pipe(Option.flatMap(Struct.get('language'))), language)),
            )
            .toSorted(Order.Number)
            .flatMap((offset): readonly Break[] =>
                Match.value({
                    mandatory: offset === text.length || MANDATORY.has(LineBreak.forChar(text.charCodeAt(offset - 1))),
                    soft: text[offset - 1] === SOFT_HYPHEN && runs.some(({ span }) => span.contains(offset - 1)),
                }).pipe(
                    Match.when({ mandatory: true }, () => [Break.Mandatory({ offset })]),
                    Match.when({ soft: true }, () => (HYPHENS[style.hyphens].soft ? [Break.Hyphenation({ offset, explicit: true })] : [])),
                    Match.orElse(() => [Break.Opportunity({ offset })]),
                ),
            );
        const segmented = Words.of(text, spans);
        const words = runs
            .flatMap(({ span }) => segmented.within(span).filter(Words.Word.$is('Letter')))
            .map(({ span }) => ({ start: span.start, word: span.slice(text) }))
            .filter(({ word }) => !word.includes(SOFT_HYPHEN))
            .flatMap((word) =>
                pipe(
                    spanAt(word.start),
                    Option.flatMap(Struct.get('key')),
                    Option.map((key) => ({ ...word, key })),
                    Option.toArray,
                ),
            );
        const hyphenators = yield* Effect.forEach(Array.dedupe(words.map(Struct.get('key'))), (key) => Effect.map(Effect.promise(languages[key]), ({ patterns }) => ({ key, hyphenate: HYPHENATOR(patterns) })), { concurrency: 'unbounded' });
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
