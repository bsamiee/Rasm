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
    static readonly graphemes = (text: string, within: Span = Span.of(text)): readonly Span[] => Array.fromIterable(GRAPHEMES.segment(within.slice(text))).map(({ index, segment }) => Span.between(within.start + index, within.start + index + segment.length));
    static readonly tile = <R extends { readonly text: string }, S extends readonly R[]>(runs: S & readonly R[]): Array.ReadonlyArray.With<S, R & { readonly span: Span }> =>
        Array.mapAccum(runs, 0, (start, run: R): readonly [number, R & { readonly span: Span }] => [start + run.text.length, { ...run, span: Span.between(start, start + run.text.length) }])[1];
    static readonly locate = <A extends { readonly span: Span }>(entries: readonly A[]) => {
        const ascending = entries.every(({ span }, index) => (entries[index - 1]?.span.end ?? 0) <= span.start);
        const firstPast = (offset: number, low = 0, high = entries.length): number => {
            const middle = Math.floor((low + high) / 2);
            const past = low < high && Array.getUnsafe(entries, middle).span.end > offset;
            return low < high ? firstPast(offset, past ? low : middle + 1, past ? middle : high) : low;
        };
        return {
            at: (offset: number): Option.Option<A> => Array.findFirst(ascending ? Array.fromNullishOr(entries[firstPast(offset)]) : entries, ({ span }) => span.contains(offset)),
            within: (span: Span): readonly A[] => (ascending ? entries.slice(firstPast(span.start), firstPast(span.end - 1) + 1) : entries).filter((entry) => entry.span.overlaps(span)),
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
        return Array.match(Span.tile(runs), { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => Equal.equals(Struct.omit(left, ['text', 'span']), Struct.omit(right, ['text', 'span']))) }).flatMap((group) =>
            [Span.hull(Array.map(group, Struct.get('span')))].filter((span) => span.overlaps(this) || Equal.equals(span, this)).map((span) => ({ ...Array.headNonEmpty(group), span: span.clip(this), text: span.clip(this).slice(text) })),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Span };
