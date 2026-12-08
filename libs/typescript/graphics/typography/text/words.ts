import { Array, Data, Equal, Number, Option, Order, Struct } from 'effect';
import { Locale, LocaleFallbacker, LocaleFallbackPriority, WordSegmenter } from 'icu';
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
const OVERRIDDEN = new Set<string>(overrides);
const FALLBACK = new LocaleFallbacker().forConfig({ priority: LocaleFallbackPriority.Language });

// --- [MODELS] --------------------------------------------------------------------------

const Word = Data.taggedEnum<Word>();

class Words extends Data.Class<{ readonly text: string; readonly words: readonly Word[] }> {
    static readonly Word = Word;
    static readonly of = (text: string, languages: readonly { readonly span: Span; readonly language: Option.Option<string> }[]): Words => {
        const owned = languages.map(({ span, language }) => ({ span, language: Option.filter(language, (tag) => Iterator.from(FALLBACK.fallbackForLocale(Locale.fromString(tag))).some((locale) => OVERRIDDEN.has(locale.toString()))) }));
        const ends = Array.dedupe([Option.none<string>(), ...owned.map(Struct.get('language'))])
            .flatMap((language) =>
                Array.fromIterable(language.pipe(Option.map(Locale.fromString), Option.match({ onNone: WordSegmenter.createAuto, onSome: WordSegmenter.createAutoWithContentLocale })).segment(text)).filter((end) =>
                    Equal.equals(Array.findFirst(owned, ({ span }) => span.contains(end - 1)).pipe(Option.flatMap(Struct.get('language'))), language),
                ),
            )
            .toSorted(Order.Number);
        return new Words({
            text,
            words: Array.window(ends, 2).flatMap(([start, end]) =>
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
