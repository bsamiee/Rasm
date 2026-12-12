import { Array, Number, Option, Order, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Interval {
    // --- [CONSTRUCTORS]

    readonly start: number;
    readonly end: number;

    private constructor(start: number, end: number) {
        this.start = start;
        this.end = end;
    }

    get duration(): number {
        return this.end - this.start;
    }

    static readonly of = (start: number, end: number): Option.Option<Interval> => (globalThis.Number.isFinite(start) && globalThis.Number.isFinite(end) && end >= start ? Option.some(new Interval(start + 0, end + 0)) : Option.none());

    static readonly fromSpan = ({ start, duration }: { readonly start: number; readonly duration: number }): Option.Option<Interval> => (start >= 0 && duration >= 0 ? Interval.of(start, start + duration) : Option.none());

    // --- [OPERATIONS]

    static readonly merge = (intervals: readonly Interval[]): readonly Interval[] =>
        sweep(
            intervals.map((interval) => ({ interval, item: interval })),
            (start, { maxEnd }) => start <= maxEnd,
        ).map((group) => new Interval(Array.headNonEmpty(group).interval.start, Array.lastNonEmpty(group).maxEnd));

    static readonly unionDuration = (intervals: readonly Interval[]): number => Number.sumAll(Interval.merge(intervals).map(Struct.get('duration')));

    static readonly clusterOverlapping = <A>(spans: readonly A[], intervalOf: (span: A) => Option.Option<Interval>): readonly (readonly A[])[] =>
        sweep(Array.getSomes(spans.map((span) => Option.map(intervalOf(span), (interval) => ({ interval, item: span })))), (start, { groupStart, maxEnd }) => start === groupStart || start < maxEnd).map((group) => group.map(Struct.get('item')));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sweep = <A>(entries: readonly { readonly interval: Interval; readonly item: A }[], joins: (start: number, state: { readonly groupStart: number; readonly maxEnd: number }) => boolean) => {
    const sorted = Array.sortWith(entries, ({ interval }) => [interval.start, interval.end] as const, Order.Tuple([Order.Number, Order.Number]));
    const [, tagged] = Array.mapAccum(sorted, { id: -1, groupStart: globalThis.Number.NaN, maxEnd: globalThis.Number.NEGATIVE_INFINITY }, (state, entry) => {
        const { start, end } = entry.interval;
        const next = joins(start, state) ? { id: state.id, groupStart: state.groupStart, maxEnd: Number.max(state.maxEnd, end) } : { id: state.id + 1, groupStart: start, maxEnd: end };
        return [next, { ...entry, id: next.id, maxEnd: next.maxEnd }] as const;
    });
    return Array.isReadonlyArrayNonEmpty(tagged) ? Array.groupWith(tagged, (left, right) => left.id === right.id) : [];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Interval };
