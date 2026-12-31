import { Array, Effect, Number, Option, Schema, Struct } from 'effect';
import { contains } from 'paper/boolean';
import { Path } from '#/path';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import { PathMeasure } from '#/queries/path-measure';
import { SpatialIndex } from '#/queries/spatial-index';

// --- [TYPES] ---------------------------------------------------------------------------

type Hit<Item> = { readonly item: Item; readonly point: Point; readonly distance: number };
type IndexedMark<Item> = { readonly order: number; readonly box: Box; readonly measure: (target: Point) => Hit<Item> };

const Mark = Schema.TaggedUnion({ Fill: { path: Path, fillRule: Path.FillRule.pipe(Schema.withConstructorDefault(Effect.succeed('nonzero' as const))) }, Stroke: { path: Path, width: Box.Extent }, Disk: { center: Point, radius: Box.Extent } });

class HitTest<out Item> {
    static readonly Mark = Mark;

    static readonly of = <A>(items: readonly A[], mark: (item: A) => typeof Mark.Type): HitTest<A> => new HitTest(items.flatMap((item, order) => Option.toArray(measureMark(mark(item))).map(({ box, reach }) => ({ order, box, measure: (target) => ({ item, ...reach(target) }) }))));

    readonly #marks: SpatialIndex<IndexedMark<Item>>;

    private constructor(marks: readonly IndexedMark<Item>[]) {
        this.#marks = SpatialIndex.of(marks, Struct.get('box'));
    }

    at(target: Point, tolerance = 0): readonly Hit<Item>[] {
        return Array.sortWith(this.#marks.nearest(target, { maxDistance: tolerance }), ({ order }) => -order, Number.Order)
            .map(({ measure }) => measure(target))
            .filter(({ distance }) => distance <= tolerance);
    }

    nearest(target: Point, maxDistance?: number): Option.Option<Hit<Item>> {
        return Option.orElse(Array.head(this.at(target)), () => this.#marks.closest(target, ({ measure }) => measure(target), maxDistance));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const reachOutline = (path: Path, target: Point, halfWidth = 0) => {
    const { point, distance } = Option.getOrThrow(PathMeasure.of(path).closest(target));
    return { point, distance: Math.max(0, distance - halfWidth) };
};

const measureMark = Mark.match({
    Fill: ({ path, fillRule }) => {
        const outline = path.close();
        const region = { paths: outline.toHandles(), fillRule };
        return Option.map(outline.bounds(), (box) => ({ box, reach: (target: Point) => (contains(region, Point.toTuple(target)) ? { point: target, distance: 0 } : reachOutline(outline, target)) }));
    },
    Stroke: ({ path, width }) => Option.map(path.bounds(), (box) => ({ box: box.pad(width / 2), reach: (target: Point) => reachOutline(path, target, width / 2) })),
    Disk: ({ center, radius }) => Option.some({ box: Box.around(center, 2 * radius), reach: (target: Point) => ({ point: center, distance: Math.max(0, Point.distance(center, target) - radius) }) }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { HitTest };
