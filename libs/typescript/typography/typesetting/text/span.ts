import { bisector } from 'd3-array';
import { Array, Data, Equal, Number, Option, Schema, SchemaGetter, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const GRAPHEMES = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
const HULL = Struct.makeReducer({ start: Number.ReducerMin, end: Number.ReducerMax });

// --- [TYPES] ---------------------------------------------------------------------------

class Span extends Data.Class<{ readonly start: number; readonly end: number }> {
    static readonly Json = Schema.Struct(Struct.Record(['start', 'end'], Schema.Natural))
        .check(Schema.makeFilter(({ start, end }) => start <= end, { expected: 'a start no later than its end' }))
        .pipe(Schema.decodeTo(Schema.instanceOf(Span), { decode: SchemaGetter.transform(({ start, end }) => Span.between(start, end)), encode: SchemaGetter.transform(({ start, end }) => ({ start, end })) }));

    static readonly of = (text: string) => new Span({ start: 0, end: text.length });
    static readonly between = (start: number, end: number) => new Span({ start, end });
    static readonly hull = (spans: Array.NonEmptyReadonlyArray<Span>) => new Span(HULL.combineAll(spans));
    static readonly graphemes = (text: string, range: Span = Span.of(text)): readonly Span[] => Array.fromIterable(GRAPHEMES.segment(range.slice(text))).map(({ index, segment }) => Span.between(range.start + index, range.start + index + segment.length));

    static readonly tile = <R extends { readonly text: string }, S extends readonly R[]>(runs: S & readonly R[]): Array.ReadonlyArray.With<S, R & { readonly span: Span }> =>
        Array.mapAccum(runs, 0, (start, run: R): readonly [number, R & { readonly span: Span }] => [start + run.text.length, { ...run, span: Span.between(start, start + run.text.length) }])[1];

    static readonly locate = <A extends { readonly span: Span }>(entries: readonly A[]) => {
        const ascending = entries.every(({ span }, index) => (entries[index - 1]?.span.end ?? 0) <= span.start);
        const ends = bisector(({ span }: A) => span.end);
        return {
            at: (offset: number): Option.Option<A> => Array.findFirst(ascending ? Array.fromNullishOr(entries[ends.right(entries, offset)]) : entries, ({ span }) => span.contains(offset)),
            overlapping: (span: Span): readonly A[] => (ascending ? entries.slice(ends.right(entries, span.start), ends.right(entries, span.end - 1) + 1) : entries).filter((entry) => entry.span.overlaps(span)),
        };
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

    overlaps(other: Span) {
        return Math.max(this.start, other.start) < Math.min(this.end, other.end);
    }

    clip(other: Span) {
        return Span.between(Math.max(this.start, other.start), Math.min(this.end, other.end));
    }

    intersection(other: Span): Option.Option<Span> {
        return this.overlaps(other) ? Option.some(this.clip(other)) : Option.none();
    }

    sliceRuns<R extends { readonly text: string }>(runs: readonly R[]): readonly (Omit<R, 'span' | 'text'> & { readonly text: string; readonly span: Span })[] {
        const text = runs.map(Struct.get('text')).join('');
        return Array.match(Span.tile(runs), { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => Equal.equals(Struct.omit(left, ['text', 'span']), Struct.omit(right, ['text', 'span']))) }).flatMap((group) => {
            const span = Span.hull(Array.map(group, Struct.get('span')));
            const clipped = span.clip(this);
            return clipped.length > 0 || Equal.equals(span, this) ? [{ ...Array.headNonEmpty(group), span: clipped, text: clipped.slice(text) }] : [];
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Span };
