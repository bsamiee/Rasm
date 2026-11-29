import { HostError } from '@rasm/object-model/host-object';
import type { Page, PageItem } from 'adobe:indesign';
import { Array, Effect, Number, Struct } from 'effect';
import { Extent } from '#/document/records.shared';
import { InDesign } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const extent = Effect.fn('extent')(function* (...placed: readonly (Page | PageItem)[]) {
    const { AnchorPoint, BoundingBoxLimits, CoordinateSpaces } = yield* InDesign;
    return yield* Effect.try({
        try: () => {
            const corners: readonly (readonly [number, number])[] = Array.flatMap(Array.cartesian(placed, [AnchorPoint.TOP_LEFT_ANCHOR, AnchorPoint.BOTTOM_RIGHT_ANCHOR]), ([each, anchor]: readonly [Page | PageItem, (typeof AnchorPoint)['TOP_LEFT_ANCHOR' | 'BOTTOM_RIGHT_ANCHOR']]) =>
                each.resolve([anchor, BoundingBoxLimits.OUTER_STROKE_BOUNDS, CoordinateSpaces.SPREAD_COORDINATES], CoordinateSpaces.SPREAD_COORDINATES),
            );
            return Extent.make(Struct.makeReducer({ top: Number.ReducerMin, left: Number.ReducerMin, bottom: Number.ReducerMax, right: Number.ReducerMax }).combineAll(Array.map(corners, ([x, y]) => ({ top: y, left: x, bottom: y, right: x }))));
        },
        catch: HostError.refused(`extent of ${Array.map(placed, (each) => each.toSpecifier()).join(', ')}`),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { extent };
