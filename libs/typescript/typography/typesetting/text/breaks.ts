import { Array, Data, Effect, Equal, Function, Match, Option, Order, pipe, Schema, Struct, UndefinedOr } from 'effect';
import { type DataProvider, LineBreak, LineBreakStrictness, LineBreakWordOption, LineSegmenter, Locale, LocaleFallbacker, LocaleFallbackPriority } from 'icu';
import { createHyphenator } from 'justif/hyphenate/liang';
import { languages } from '#/hyphenation/languages';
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

const SOFT_HYPHEN = '\u{AD}';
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
    static readonly of = Effect.fn('Breaks.of')(function* (text: string, style: Pick<ParagraphStyle, 'lineBreak' | 'hyphens'> & { readonly dictionaries?: Option.Option<DataProvider> | undefined }, spans: readonly { readonly span: Span; readonly language: Option.Option<string> }[]) {
        const applied = APPLIED.strictness[style.lineBreak.strictness] && APPLIED.words[style.lineBreak.words];
        const options = { strictness: LineBreakStrictness[style.lineBreak.strictness], wordOption: LineBreakWordOption[style.lineBreak.words] };
        const dictionaries = yield* UndefinedOr.match(style.dictionaries, { onUndefined: () => Words.dictionaries(text), onDefined: Effect.succeed });
        const opportunities = Array.dedupeWith([Option.none<string>(), ...spans.map(Struct.get('language'))], Equal.equals).flatMap((language) => {
            const locale = language.pipe(Option.map(Locale.fromString), Option.getOrNull);
            return Array.fromIterable(
                Option.match(dictionaries, {
                    onNone: () => LineSegmenter.dictionaryWithOptions(locale, options),
                    onSome: (provider) => LineSegmenter.dictionaryWithOptionsAndProvider(provider, locale, options),
                }).segment(text),
            )
                .filter((offset) => offset > 0 && Equal.equals(Array.findFirst(spans, ({ span }) => span.contains(offset - 1)).pipe(Option.flatMap(Struct.get('language'))), language))
                .flatMap((offset): readonly Break[] =>
                    Match.value({
                        mandatory: offset === text.length || MANDATORY.has(LineBreak.forChar(text.charCodeAt(offset - 1))),
                        soft: applied && text[offset - 1] === SOFT_HYPHEN,
                    }).pipe(
                        Match.when({ mandatory: true }, () => [Break.Mandatory({ offset })]),
                        Match.when({ soft: true }, () => (HYPHENS[style.hyphens].soft ? [Break.Hyphenation({ offset, explicit: true })] : [])),
                        Match.orElse(() => [Break.Opportunity({ offset })]),
                    ),
                );
        });
        const hyphenators = yield* Effect.forEach(
            spans.flatMap(({ span, language }) =>
                pipe(
                    applied && HYPHENS[style.hyphens].patterns ? language : Option.none(),
                    Option.flatMap((tag) => {
                        const locale = new Intl.Locale(tag);
                        const maximized = locale.maximize();
                        return Array.findFirst(
                            [
                                locale.toString(),
                                ...[tag, maximized.baseName].flatMap((each) =>
                                    Iterator.from(FALLBACK.fallbackForLocale(Locale.fromString(each)))
                                        .map(String)
                                        .toArray(),
                                ),
                                ...Option.fromUndefinedOr(maximized.script).pipe(
                                    Option.map((script) => new Intl.Locale('mul', { script }).toString()),
                                    Option.toArray,
                                ),
                            ],
                            isHyphenated,
                        );
                    }),
                    Option.map((key) => ({ span, key })),
                    Option.toArray,
                ),
            ),
            ({ span, key }) => Effect.map(Effect.promise(languages[key]), ({ default: patterns }) => ({ span, hyphenate: HYPHENATOR(patterns) })),
            { concurrency: 'unbounded' },
        );
        const words = Array.match(hyphenators, {
            onEmpty: Array.empty,
            onNonEmpty: () => {
                const segmented = Words.of(text, spans, dictionaries);
                return ScriptRun.of(text)
                    .filter(({ spacing }) => HYPHENATES[spacing])
                    .flatMap(({ span }) => segmented.within(span))
                    .filter((word) => Words.Word.$is('Letter')(word) && !word.span.slice(text).includes(SOFT_HYPHEN));
            },
        });
        const points = hyphenators.flatMap(({ span, hyphenate }) =>
            words
                .filter((word) => span.contains(word.span.start))
                .flatMap((word) => {
                    const [composed, ends] = Array.mapAccum(Span.graphemes(text, word.span), '', (held, grapheme) => {
                        const next = `${held}${grapheme.slice(text).normalize('NFC')}`;
                        return [next, [next.length, grapheme.end] as const] as const;
                    });
                    const source = new Map(ends);
                    const [, starts] = Array.mapAccum(hyphenate(composed), 0, (at, fragment) => [at + fragment.length, at] as const);
                    return starts.flatMap((at) => Option.toArray(Option.fromUndefinedOr(source.get(at)))).map((offset) => Break.Hyphenation({ offset, explicit: false }));
                }),
        );
        return new Breaks({ text, breaks: Array.sortWith([...opportunities, ...points], Struct.get('offset'), Order.Number) });
    });

    within(span: Span) {
        return this.breaks.filter(({ offset }) => span.start < offset && offset <= span.end);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isHyphenated = Schema.is(Hyphenated);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Breaks };
