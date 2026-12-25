import { Array, Number, Order } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const settle = (runs: readonly { readonly level: number; readonly count: number }[], next: { readonly level: number; readonly count: number }): readonly { readonly level: number; readonly count: number }[] => {
    const last = runs.at(-1);
    const count = (last?.count ?? 0) + next.count;
    return last === undefined || last.level <= next.level ? [...runs, next] : settle(runs.slice(0, -1), { count, level: (last.level * last.count + next.level * next.count) / count });
};

const placeLabels = <Label extends { readonly position: number; readonly size: number; readonly weight: number }>(labels: readonly Label[], { start, end, gap = 0 }: { readonly start: number; readonly end: number; readonly gap?: number }): readonly Label[] => {
    const [, fittingLabels] = Array.mapAccum(
        Array.sortWith(labels, ({ weight }) => weight, Order.flip(Number.Order)),
        end - start + gap,
        (room, label) => {
            const left = room - label.size - gap;
            return left < 0 ? [room, []] : [left, [label]];
        },
    );
    const [used, stacked] = Array.mapAccum(
        Array.sortWith(fittingLabels.flat(), ({ position }) => position, Number.Order),
        0,
        (before, label) => [before + label.size + gap, { label, before }],
    );
    const clampLevel = Number.clamp({ minimum: start, maximum: end + gap - used });
    const levels = stacked
        .map(({ label, before }) => ({ level: label.position - label.size / 2 - before, count: 1 }))
        .reduce(settle, [])
        .flatMap(({ level, count }) => Array.replicate(clampLevel(level), count));
    return Array.zipWith(stacked, levels, ({ label, before }, level) => ({ ...label, position: level + before + label.size / 2 }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { placeLabels };
