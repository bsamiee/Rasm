import { Array, Equal, Number, Option, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GRAPHEMES = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
const HULL = Struct.makeReducer({ start: Number.ReducerMin, end: Number.ReducerMax });

// --- [MODELS] --------------------------------------------------------------------------

class Span extends Schema.Class<Span, { readonly brand: unique symbol }>('Span')(Schema.Struct(Struct.Record(['start', 'end'], Schema.Natural)).check(Schema.makeFilter(({ start, end }) => start <= end, { expected: 'start <= end' }))) {
    static readonly of = (text: string) => Span.make({ start: 0, end: text.length });
    static readonly hull = (spans: Array.NonEmptyReadonlyArray<Span>) => Span.make(HULL.combineAll(spans));
    static readonly graphemes = (text: string, within: Span = Span.of(text)): readonly Span[] => Array.fromIterable(GRAPHEMES.segment(within.slice(text))).map(({ index, segment }) => Span.make({ start: within.start + index, end: within.start + index + segment.length }));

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
        return Option.isSome(this.intersection(other));
    }
    intersection(other: Span): Option.Option<Span> {
        return Option.liftPredicate({ start: Math.max(this.start, other.start), end: Math.min(this.end, other.end) }, ({ start, end }) => start < end).pipe(Option.map((bounds) => Span.make(bounds)));
    }
    sliceRuns<R extends { readonly text: string }>(runs: readonly R[]): readonly (Omit<R, 'span' | 'text'> & { readonly text: string; readonly span: Span })[] {
        const text = runs.map(Struct.get('text')).join('');
        const [, placed] = Array.mapAccum(runs, 0, (at, run): readonly [number, R & { readonly span: Span }] => [at + run.text.length, { ...run, span: Span.make({ start: at, end: at + run.text.length }) }]);
        return Array.match(placed, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => Equal.equals(Struct.omit(left, ['text', 'span']), Struct.omit(right, ['text', 'span']))) }).flatMap((group) => {
            const span = Span.hull(Array.map(group, Struct.get('span')));
            return this.intersection(span).pipe(
                Option.orElse(() => Option.liftPredicate(span, (held) => Equal.equals(held, this))),
                Option.toArray,
                Array.map((clipped) => ({ ...Array.headNonEmpty(group), span: clipped, text: clipped.slice(text) })),
            );
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Span };
