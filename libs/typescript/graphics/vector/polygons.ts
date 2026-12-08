import { Array, Filter, Number, Option, Struct } from 'effect';
import { Box } from '#/box';
import type { Path } from '#/path';

// --- [OPERATIONS] ----------------------------------------------------------------------

const polygons = (paths: readonly Path[], { extraBox, pad = 0, minFeature = 0, tolerance }: { readonly extraBox?: Box; readonly pad?: number; readonly minFeature?: number; readonly tolerance?: number | undefined } = {}) => {
    const { minX, minY, maxX, maxY, width, height } = Option.getOrElse(Box.unionAll([...paths.flatMap((path) => Option.toArray(path.bounds())), ...Array.fromNullishOr(extraBox)]), () => Box.zero);
    const reach = Math.max(Math.abs(minX), Math.abs(minY), Math.abs(maxX), Math.abs(maxY)) + pad;
    const span = Math.max(width, height, pad);
    const step = tolerance ?? Number.ReducerMin.combineAll([span > 0 ? span : reach, minFeature].filter((value) => value > 0)) / 1000;
    return {
        tolerance: step,
        precision: Number.clamp(Math.min(Math.ceil(-Math.log10(step)), Math.floor(Math.log10(Number.Number.MAX_SAFE_INTEGER / reach))), { minimum: -8, maximum: 8 }),
        rings: (path: Path, minClosed = 3) => {
            const [closed, open] = Array.partition(path.flatten(step), Filter.fromPredicate(Struct.get('closed')));
            return { closed: closed.filter(({ points }) => points.length >= minClosed).map(Struct.get('points')), open: open.filter(({ points }) => points.length >= 2).map(Struct.get('points')) };
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { polygons };
