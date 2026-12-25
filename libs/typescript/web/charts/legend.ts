import { quantile } from '@tanstack/charts/transform/reduce';
import type { ChartKey, ResolvedColorScale } from '@tanstack/charts/types';
import { Predicate } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LOWER: Readonly<Record<'continuous' | 'quantile' | 'quantize' | 'threshold', (domain: readonly number[], index: number, count: number) => number | undefined>> = {
    continuous: (domain, index, count) => domain[Math.round((index * (domain.length - 1)) / Math.max(1, count - 1))],
    quantize: ([start = 0, end = 0], index, count) => start + (index * (end - start)) / count,
    threshold: (domain, index) => domain[index - 1],
    quantile: (values, index, count) => quantile(index / count)({ values, data: [], indexes: [], group: {} }),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const legendOf = ({ kind = 'categorical', domain, range, thresholds, map }: ResolvedColorScale): readonly { readonly key: string; readonly value: ChartKey | undefined; readonly color: string }[] =>
    kind === 'categorical' ? domain.map((value) => ({ key: `${value}`, value, color: map(value) })) : range.map((color, index) => ({ key: `${index}`, value: thresholds === undefined ? LOWER[kind](domain.filter(Predicate.isNumber), index, range.length) : thresholds[index - 1], color }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { legendOf };
