import { type BandScale, scaleBand } from '@tanstack/charts/scales/band';
import type { ChartKey } from '@tanstack/charts/types';

// --- [OPERATIONS] ----------------------------------------------------------------------

const packedScale = <Key extends ChartKey = string>({ gap = 4, maximum = Number.POSITIVE_INFINITY }: { readonly gap?: number; readonly maximum?: number } = {}, scale: BandScale<Key> = scaleBand<Key>()): BandScale<Key> => {
    const { copy, range } = scale;
    const pack = ([start = 0, end = start]: readonly number[]) => {
        const count = Math.max(1, scale.domain().length);
        const between = Math.min(gap, (end - start) / (2 * count - 1));
        const thickness = Math.min(maximum, (end - start - between * (count - 1)) / count);
        const around = (end - start - thickness * count - between * (count - 1)) / 2;
        scale.paddingInner(between / (thickness + between || 1));
        return range([start + around, end - around]);
    };
    return Object.assign(scale, { copy: () => packedScale({ gap, maximum }, copy()), range: (span?: Iterable<number>) => (span === undefined ? range() : pack([...span])) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { packedScale };
