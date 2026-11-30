import { Array, Equal, Number, Option, Schema, Struct } from 'effect';
import { GraphemeClusterSegmenter } from 'icu';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORDS = /\P{White_Space}+/gu;
const NUMERALS = /\p{Nd}+/gu;
const GRAPHEMES = new GraphemeClusterSegmenter();

// --- [MODELS] --------------------------------------------------------------------------

class Span extends Schema.Class<Span, { readonly brand: unique symbol }>('Span')(Schema.Struct(Struct.Record(['start', 'end'], Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)))).check(Schema.makeFilter(({ start, end }) => start <= end, { description: 'start <= end' })), {
    description: 'UTF-16 range, end exclusive',
}) {
    static readonly styled = <R extends { readonly text: string }>(runs: readonly R[], first: number, last: number): readonly (R & { readonly start: number; readonly end: number })[] => {
        const [, placed] = Array.mapAccum(runs, 0, (at, run): readonly [number, R & { readonly start: number; readonly end: number }] => [at + run.text.length, { ...run, start: at, end: at + run.text.length }]);
        return Array.match(placed, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => Equal.equals(Struct.omit(left, ['text', 'start', 'end']), Struct.omit(right, ['text', 'start', 'end']))) })
            .map((group) => ({ ...Array.headNonEmpty(group), end: Array.lastNonEmpty(group).end, text: group.map(Struct.get('text')).join('') }))
            .filter((span) => (span.start < last && span.end > first) || (span.start === first && span.end === last))
            .map((span) => ({ ...span, start: Math.max(span.start, first), end: Math.min(span.end, last), text: span.text.slice(Math.max(span.start, first) - span.start, Math.min(span.end, last) - span.start) }));
    };
    static readonly #matches =
        (pattern: RegExp) =>
        (text: string, within: Span = Span.make({ start: 0, end: text.length })): readonly Span[] =>
            within
                .slice(text)
                .matchAll(pattern)
                .map(({ 0: found, index }) => Span.make({ start: within.start + index, end: within.start + index + found.length }))
                .toArray();
    static readonly words = Span.#matches(WORDS);
    static readonly numerals = Span.#matches(NUMERALS);
    static readonly graphemes = (text: string, within: Span): readonly Span[] => {
        const breaks = Array.unfold(GRAPHEMES.segment(within.slice(text)), (segments) => Option.map(Option.liftPredicate(segments.next(), Number.isGreaterThanOrEqualTo(0)), (at) => [within.start + at, segments] as const));
        return Array.window(breaks, 2).map(([start, end]) => Span.make({ start, end }));
    };

    get length() {
        return this.end - this.start;
    }
    slice(text: string) {
        return text.slice(this.start, this.end);
    }
    contains(offset: number) {
        return this.start <= offset && offset < this.end;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const expandToWords = (text: string, first: number, last: number): readonly [number, number] =>
    Span.words(text)
        .filter(({ start, end }) => start < last && first < end)
        .reduce<readonly [number, number]>(([from, to], { start, end }) => [Math.min(from, start), Math.max(to, end)], [first, last]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { expandToWords, Span };
