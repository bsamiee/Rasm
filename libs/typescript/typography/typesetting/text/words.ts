import { Array, Data, Effect, Equal, Number, Option, Order, Struct } from 'effect';
import { CodePointMapData8, type DataProvider, LineBreak, Locale, LocaleFallbacker, LocaleFallbackPriority, WordSegmenter } from 'icu';
import overrides from 'icu/dist/word-overrides.json' with { type: 'json' };
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Word = Data.TaggedEnum<{
    Letter: { readonly span: Span };
    Number: { readonly span: Span };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BOUNDS = Struct.makeReducer({ start: Number.ReducerMin, end: Number.ReducerMax });
const SIGNIFICANT = { Letter: /[\p{Alphabetic}--\p{M}]/v, Number: /\p{Nd}/v } as const satisfies Record<Word['_tag'], RegExp>;
const COMPLEX = new Set(CodePointMapData8.createLineBreak().iterRangesForValue(LineBreak.ComplexContext.toIntegerValue()));
const OVERRIDDEN = new Set<string>(overrides);
const FALLBACK = new LocaleFallbacker().forConfig({ priority: LocaleFallbackPriority.Language });

// --- [MODELS] --------------------------------------------------------------------------

const Word = Data.taggedEnum<Word>();

class Words extends Data.Class<{ readonly text: string; readonly words: readonly Word[] }> {
    static readonly Word = Word;
    static readonly dictionaries = (text: string): Effect.Effect<Option.Option<DataProvider>> => (Iterator.from(text).some((character) => COMPLEX.has(character.codePointAt(0) ?? 0)) ? Effect.asSome(Effect.promise(() => import('icu/dictionaries')).pipe(Effect.map(Struct.get('dictionaries')))) : Effect.succeedNone);
    static readonly of = (text: string, languages: readonly { readonly span: Span; readonly language: Option.Option<string> }[], dictionaries: Option.Option<DataProvider>): Words => {
        const owned = languages.map(({ span, language }) => ({ span, language: Option.filter(language, (tag) => Iterator.from(FALLBACK.fallbackForLocale(Locale.fromString(tag))).some((locale) => OVERRIDDEN.has(locale.toString()))) }));
        const ends = Array.dedupe([Option.none<string>(), ...owned.map(Struct.get('language'))])
            .flatMap((language) => {
                const locale = Option.match(language, { onNone: Locale.unknown, onSome: Locale.fromString });
                return [
                    WordSegmenter.createDictionaryWithContentLocale(locale),
                    ...dictionaries.pipe(
                        Option.map((provider) => WordSegmenter.createDictionaryWithContentLocaleAndProvider(provider, locale)),
                        Option.toArray,
                    ),
                ]
                    .flatMap((segmenter) => Array.fromIterable(segmenter.segment(text)))
                    .filter((end) => Equal.equals(Array.findFirst(owned, ({ span }) => span.contains(end - 1)).pipe(Option.flatMap(Struct.get('language'))), language));
            })
            .toSorted(Order.Number);
        return new Words({
            text,
            words: Array.window(Array.dedupeAdjacent(ends), 2).flatMap(([start, end]) =>
                Array.findFirst(Struct.keys(SIGNIFICANT), (tag) => SIGNIFICANT[tag].test(text.slice(start, end))).pipe(
                    Option.map((tag) => Word[tag]({ span: Span.make({ start, end }) })),
                    Option.toArray,
                ),
            ),
        });
    };

    within(span: Span): readonly Word[] {
        return this.words.filter((word) => word.span.overlaps(span)).map((word) => Word[word._tag]({ span: Span.make({ start: Math.max(word.span.start, span.start), end: Math.min(word.span.end, span.end) }) }));
    }
    numbers(span: Span): readonly Span[] {
        return this.within(span).filter(Word.$is('Number')).map(Struct.get('span'));
    }
    around(span: Span): Span {
        return Span.make(BOUNDS.combineAll([span, ...this.words.map(Struct.get('span')).filter((word) => word.overlaps(span) || word.contains(span.start))]));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Words };
