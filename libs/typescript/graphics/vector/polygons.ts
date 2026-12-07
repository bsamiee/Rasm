import { Array, Filter, Number, Option, Struct } from 'effect';
import { Box } from '#/box';
import type { Path } from '#/path';

// --- [OPERATIONS] ----------------------------------------------------------------------

const polygons = (paths: readonly Path[], { extraBox, pad = 0, minFeature = 0, tolerance, precision }: { readonly extraBox?: Box; readonly pad?: number; readonly minFeature?: number; readonly tolerance?: number | undefined; readonly precision?: number | undefined } = {}) => {
    const { minX, minY, maxX, maxY, width, height } = Option.getOrElse(Box.unionAll([...paths.flatMap((path) => Option.toArray(path.bounds())), ...Array.fromNullishOr(extraBox)]), () => Box.zero);
    const reach = Math.max(Math.abs(minX), Math.abs(minY), Math.abs(maxX), Math.abs(maxY)) + pad;
    const span = Math.max(width, height, pad);
    const detail = Number.ReducerMin.combineAll([span > 0 ? span : reach, minFeature].filter((value) => value > 0));
    const step = tolerance ?? Number.clamp(detail * 1e-3, { minimum: 1e-6, maximum: 0.25 });
    return {
        precision: Number.clamp(precision ?? Number.clamp(Math.ceil(6 - Math.log10(detail)), { minimum: 0, maximum: Math.floor(13 - Math.log10(reach)) }), { minimum: -8, maximum: 8 }),
        rings: (path: Path, minClosed = 3) => {
            const [closed, open] = Array.partition(path.flatten(step), Filter.fromPredicate(Struct.get('closed')));
            return { closed: closed.filter(({ points }) => points.length >= minClosed).map(Struct.get('points')), open: open.filter(({ points }) => points.length >= 2).map(Struct.get('points')) };
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { polygons };
