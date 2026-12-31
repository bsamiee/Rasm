import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Number, Option, Order, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const byDistance = Order.mapInput(Number.Order, ({ distance }: { readonly distance: number }) => distance);

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Guide = Schema.Struct({ axis: Schema.Literals(['x', 'y']), position: Schema.Finite, start: Schema.Finite, end: Schema.Finite });
const Item = Schema.Struct({ position: Point, size: Box.Size, scale: Positive, excludedIds: Schema.Array(Schema.String), targetId: Schema.Option(Schema.String) });
const Result = Schema.Struct({ position: Point, targetId: Schema.Option(Schema.String), guides: Schema.Array(Guide) });

const pixels = (value: number) => Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(value)));

const Rule = Schema.TaggedUnion({
    Points: { targets: Schema.Array(Schema.Struct({ id: Schema.String, position: Point })), captureRadius: pixels(8), releaseRadius: pixels(12), switchDistance: pixels(2) },
    Edges: { neighbors: Schema.Array(Schema.Struct({ id: Schema.String, box: Box })), tolerance: pixels(6), searchDistance: pixels(400) },
    Lattice: { x: Positive, y: Positive },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const alignmentLines = { x: ({ minX, maxX, center }: Box) => [minX, center.x, maxX], y: ({ minY, maxY, center }: Box) => [minY, center.y, maxY] };

const nearest = <A extends { readonly distance: number }>(candidates: readonly A[]): Option.Option<A> => Array.match(candidates, { onEmpty: Option.none<A>, onNonEmpty: (measuredCandidates) => Option.some(Array.min(measuredCandidates, byDistance)) });

const resolve = (rule: typeof Rule.Type, { position, size, scale, excludedIds, targetId }: typeof Item.Type): typeof Result.Type =>
    Rule.match(rule, {
        Points: ({ targets, captureRadius, releaseRadius, switchDistance }) => {
            const candidates = targets.filter(({ id }) => !excludedIds.includes(id)).map((target) => ({ ...target, distance: Point.distance(target.position, position) * scale }));
            const snappedCandidate = Option.filter(nearest(candidates), ({ distance }) => distance <= captureRadius);
            const current = Array.findFirst(candidates, ({ id, distance }) => Option.contains(targetId, id) && distance <= releaseRadius && !Option.exists(snappedCandidate, (rival) => rival.distance + switchDistance < distance));
            const target = Option.orElse(current, () => snappedCandidate);
            return { position: Option.match(target, { onNone: () => position, onSome: (point) => point.position }), targetId: Option.map(target, ({ id }) => id), guides: [] };
        },
        Edges: ({ neighbors, tolerance, searchDistance }) => {
            const box = Box.make({ ...position, ...size });
            const searchArea = box.pad(searchDistance / scale);
            const nearby = neighbors.filter((neighbor) => !excludedIds.includes(neighbor.id) && searchArea.intersects(neighbor.box));
            const align = (axis: 'x' | 'y') =>
                nearest(nearby.flatMap((neighbor) => Array.cartesianWith(alignmentLines[axis](box), alignmentLines[axis](neighbor.box), (boxLine, line) => ({ shift: line - boxLine, distance: Math.abs(line - boxLine) * scale, line, neighbor: neighbor.box }))).filter(({ distance }) => distance <= tolerance));
            const vertical = align('x');
            const horizontal = align('y');
            const getShift = (alignment: typeof vertical) => Option.match(alignment, { onNone: () => 0, onSome: ({ shift }) => shift });
            const alignedBox = box.translate(Point.of(getShift(vertical), getShift(horizontal)));
            return {
                position: Point.of(alignedBox.x, alignedBox.y),
                targetId: Option.none(),
                guides: Array.getSomes([
                    Option.map(vertical, ({ line, neighbor }) => ({ axis: 'x' as const, position: line, start: Math.min(alignedBox.minY, neighbor.minY), end: Math.max(alignedBox.maxY, neighbor.maxY) })),
                    Option.map(horizontal, ({ line, neighbor }) => ({ axis: 'y' as const, position: line, start: Math.min(alignedBox.minX, neighbor.minX), end: Math.max(alignedBox.maxX, neighbor.maxX) })),
                ]),
            };
        },
        Lattice: ({ x, y }) => ({ position: Point.of(Math.round(position.x / x) * x, Math.round(position.y / y) * y), targetId: Option.none(), guides: [] }),
    });

const Snapping = Object.assign(Rule, { Result, resolve });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Snapping };
