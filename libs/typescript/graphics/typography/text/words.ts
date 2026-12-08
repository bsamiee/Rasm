import { Array, Data, Equal, Number, Option, Order, Struct } from 'effect';
import { Locale, WordSegmenter } from 'icu';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Word = Data.TaggedEnum<{
    Letter: { readonly span: Span };
    Number: { readonly span: Span };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BOUNDS = Struct.makeReducer({ start: Number.ReducerMin, end: Number.ReducerMax });
const SIGNIFICANT = { Letter: /[\p{Alphabetic}--\p{M}]/v, Number: /\p{Nd}/v } as const satisfies Record<Word['_tag'], RegExp>;

// --- [MODELS] --------------------------------------------------------------------------

const Word = Data.taggedEnum<Word>();

class Words extends Data.Class<{ readonly text: string; readonly words: readonly Word[] }> {
    static readonly Word = Word;
    static readonly of = (text: string, languages: readonly { readonly span: Span; readonly language: Option.Option<string> }[]): Words => {
        const ends = Array.dedupe([Option.none<string>(), ...languages.map(Struct.get('language'))])
            .flatMap((language) =>
                Array.unfold(language.pipe(Option.map(Locale.fromString), Option.match({ onNone: WordSegmenter.createAuto, onSome: WordSegmenter.createAutoWithContentLocale })).segment(text), (iterator) =>
                    Option.map(Option.liftPredicate(iterator.next(), Number.isGreaterThanOrEqualTo(0)), (end) => [end, iterator] as const),
                ).filter((end) => Equal.equals(Array.findFirst(languages, ({ span }) => span.contains(end - 1)).pipe(Option.flatMap(Struct.get('language'))), language)),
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
