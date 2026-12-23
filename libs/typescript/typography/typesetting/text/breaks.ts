import { Array, Data, Effect, Equal, Function, Match, Option, Order, pipe, Record, Struct, UndefinedOr } from 'effect';
import { type DataProvider, LineBreak, LineBreakStrictness, LineBreakWordOption, LineSegmenter, Locale, LocaleFallbacker, LocaleFallbackPriority } from 'icu';
import { createHyphenator } from 'justif/hyphenate/liang';
import { languages } from '#/hyphenation/languages';
import type { ParagraphStyle } from '#/style/paragraph';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import { Words } from '#/text/words';

// --- [VALUES] --------------------------------------------------------------------------

const SOFT_HYPHEN = '\u{AD}';
const MANDATORY = new Set([LineBreak.MandatoryBreak, LineBreak.CarriageReturn, LineBreak.LineFeed, LineBreak.NextLine]);
const FALLBACK = new LocaleFallbacker().forConfig({ priority: LocaleFallbackPriority.Language });
const loaders = new Map<string, (typeof languages)[keyof typeof languages]>(Record.toEntries(languages));

// --- [TYPES] ---------------------------------------------------------------------------

type Break = Data.TaggedEnum<{ Mandatory: { readonly offset: number }; Opportunity: { readonly offset: number }; Hyphenation: { readonly offset: number; readonly explicit: boolean } }>;

const Break = Data.taggedEnum<Break>();

class Breaks extends Data.Class<{ readonly text: string; readonly breaks: readonly Break[] }> {
    static readonly Break = Break;
    static readonly of = Effect.fn('Breaks.of')(function* (text: string, style: Pick<ParagraphStyle, 'lineBreak' | 'hyphens'> & { readonly dictionaries?: Option.Option<DataProvider> | undefined }, spans: readonly { readonly span: Span; readonly language: Option.Option<string> }[]) {
        const options = { strictness: LineBreakStrictness[style.lineBreak.strictness], wordOption: LineBreakWordOption[style.lineBreak.words] };
        const applied = options.strictness !== LineBreakStrictness.Anywhere && options.wordOption !== LineBreakWordOption.BreakAll;
        const dictionaries = yield* UndefinedOr.match(style.dictionaries, { onUndefined: () => Words.dictionaries(text), onDefined: Effect.succeed });
        const opportunities = Array.dedupeWith([Option.none<string>(), ...spans.map(Struct.get('language'))], Equal.equals).flatMap((language) => {
            const locale = language.pipe(Option.map(Locale.fromString), Option.getOrNull);
            return Array.fromIterable(Option.match(dictionaries, { onNone: () => LineSegmenter.dictionaryWithOptions(locale, options), onSome: (provider) => LineSegmenter.dictionaryWithOptionsAndProvider(provider, locale, options) }).segment(text))
                .filter((offset) => offset > 0 && Equal.equals(Array.findFirst(spans, ({ span }) => span.contains(offset - 1)).pipe(Option.flatMap(Struct.get('language'))), language))
                .flatMap((offset): readonly Break[] =>
                    Match.value({ mandatory: offset === text.length || MANDATORY.has(LineBreak.forChar(text.charCodeAt(offset - 1))), soft: applied && text[offset - 1] === SOFT_HYPHEN }).pipe(
                        Match.when({ mandatory: true }, () => [Break.Mandatory({ offset })]),
                        Match.when({ soft: true }, () => (style.hyphens === 'none' ? [] : [Break.Hyphenation({ offset, explicit: true })])),
                        Match.orElse(() => [Break.Opportunity({ offset })]),
                    ),
                );
        });
        const hyphenators = yield* Effect.forEach(
            spans.flatMap(({ span, language }) =>
                pipe(
                    applied && style.hyphens === 'auto' ? language : Option.none(),
                    Option.flatMap((tag) => {
                        const locale = new Intl.Locale(tag);
                        const maximized = locale.maximize();
                        const fallback = [tag, maximized.baseName].values().flatMap((name) => Iterator.from(FALLBACK.fallbackForLocale(Locale.fromString(name))).map(String));
                        const scriptLocale = Option.map(Option.fromUndefinedOr(maximized.script), (script) => new Intl.Locale('mul', { script }).toString());
                        return Option.fromIterable(Iterator.concat([locale.toString()], fallback, Option.toArray(scriptLocale)).flatMap((name) => Array.fromNullishOr(loaders.get(name))));
                    }),
                    Option.map((load) => ({ span, load })),
                    Option.toArray,
                ),
            ),
            ({ span, load }) => Effect.map(Effect.promise(load), ({ default: patterns }) => ({ span, hyphenate: HYPHENATOR(patterns) })),
            { concurrency: 'unbounded' },
        );
        const words = Array.match(hyphenators, {
            onEmpty: Array.empty,
            onNonEmpty: () => {
                const segmented = Words.of(text, spans, dictionaries);
                return ScriptRun.of(text)
                    .filter(({ spacing }) => spacing === 'other')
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

const HYPHENATOR = Function.memoize(createHyphenator);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Breaks };
