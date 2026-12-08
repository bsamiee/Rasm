import { Array, Data, Equal, Number, Option, Order, Struct } from 'effect';
import { Locale, SegmenterWordType, WordSegmenter } from 'icu';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Word = Data.TaggedEnum<{
    Letter: { readonly span: Span };
    Number: { readonly span: Span };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BOUNDS = Struct.makeReducer({ start: Number.ReducerMin, end: Number.ReducerMax });
const BY_END = Order.mapInput(Order.Number, ({ end }: { readonly end: number }) => end);

// --- [MODELS] --------------------------------------------------------------------------

const Word = Data.taggedEnum<Word>();

class Words extends Data.Class<{ readonly text: string; readonly words: readonly Word[] }> {
    static readonly Word = Word;
    static readonly #types = new Map<SegmenterWordType, (word: { readonly span: Span }) => Word>([
        [SegmenterWordType.Letter, Word.Letter],
        [SegmenterWordType.Number, Word.Number],
    ]);
    static readonly of = (text: string, languages: readonly { readonly span: Span; readonly language: Option.Option<string> }[]): Words => {
        const ends = Array.dedupeWith([Option.none<string>(), ...languages.map(Struct.get('language'))], Equal.equals)
            .flatMap((language) =>
                Array.unfold(Option.match(language, { onNone: () => WordSegmenter.createAuto(), onSome: (tag) => WordSegmenter.createAutoWithContentLocale(Locale.fromString(tag)) }).segment(text), (iterator) =>
                    Option.map(
                        Option.liftPredicate(iterator.next(), (end) => end >= 0),
                        (end) => [{ end, type: iterator.wordType }, iterator] as const,
                    ),
                ).filter(({ end }) => end > 0 && Equal.equals(Array.findFirst(languages, ({ span }) => span.contains(end - 1)).pipe(Option.flatMap(Struct.get('language'))), language)),
            )
            .toSorted(BY_END);
        const [, words] = Array.mapAccum(ends, 0, (start, { end, type }) => [end, Option.map(Option.fromUndefinedOr(Words.#types.get(type)), (make) => make({ span: Span.make({ start, end }) }))] as const);
        return new Words({ text, words: Array.getSomes(words) });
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
