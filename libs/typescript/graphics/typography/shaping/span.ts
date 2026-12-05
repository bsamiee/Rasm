import { Array, Equal, Number, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORDS = /\P{White_Space}+/gu;
const NUMERALS = /\p{Nd}+/gu;
const GRAPHEMES = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
const BOUNDS = Struct.makeReducer({ start: Number.ReducerMin, end: Number.ReducerMax });

// --- [MODELS] --------------------------------------------------------------------------

class Span extends Schema.Class<Span, { readonly brand: unique symbol }>('Span')(Schema.Struct(Struct.Record(['start', 'end'], Schema.Natural)).check(Schema.makeFilter(({ start, end }) => start <= end, { expected: 'start <= end' }))) {
    static readonly of = (text: string) => Span.make({ start: 0, end: text.length });
    static readonly #matches =
        (pattern: RegExp) =>
        (text: string, within: Span = Span.of(text)): readonly Span[] =>
            within
                .slice(text)
                .matchAll(pattern)
                .map(({ 0: found, index }) => Span.make({ start: within.start + index, end: within.start + index + found.length }))
                .toArray();
    static readonly words = Span.#matches(WORDS);
    static readonly numerals = Span.#matches(NUMERALS);
    static readonly graphemes = (text: string, within: Span = Span.of(text)): readonly Span[] =>
        Iterator.from(GRAPHEMES.segment(within.slice(text)))
            .map(({ index, segment }) => Span.make({ start: within.start + index, end: within.start + index + segment.length }))
            .toArray();

    get length() {
        return this.end - this.start;
    }
    slice(text: string) {
        return text.slice(this.start, this.end);
    }
    contains(offset: number) {
        return this.start <= offset && offset < this.end;
    }
    overlaps(other: Span) {
        return Math.max(this.start, other.start) < Math.min(this.end, other.end);
    }
    expandToWords(text: string): Span {
        return Span.make(BOUNDS.combineAll([this, ...Span.words(text).filter((word) => this.overlaps(word))]));
    }
    sliceRuns<R extends { readonly text: string }>(runs: readonly R[]): readonly (Omit<R, 'span' | 'text'> & { readonly text: string; readonly span: Span })[] {
        const [, placed] = Array.mapAccum(runs, 0, (at, run): readonly [number, Omit<R, 'span' | 'text'> & { readonly text: string; readonly span: Span }] => [at + run.text.length, { ...run, text: run.text, span: Span.make({ start: at, end: at + run.text.length }) }]);
        return Array.match(placed, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => Equal.equals(Struct.omit(left, ['text', 'span']), Struct.omit(right, ['text', 'span']))) })
            .map((group) => ({ ...Array.headNonEmpty(group), span: Span.make({ start: Array.headNonEmpty(group).span.start, end: Array.lastNonEmpty(group).span.end }), text: group.map(Struct.get('text')).join('') }))
            .filter(({ span }) => this.overlaps(span) || Equal.equals(span, this))
            .map((run) => {
                const clipped = Span.make({ start: Math.max(run.span.start, this.start), end: Math.min(run.span.end, this.end) });
                return { ...run, span: clipped, text: run.text.slice(clipped.start - run.span.start, clipped.end - run.span.start) };
            });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Span };
