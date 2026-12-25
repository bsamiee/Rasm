import { Array, Effect, Function, Number, Option, Schema, Struct } from 'effect';
import { contains } from 'paper/boolean';
import { Path } from '#/path';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import { PathMeasure } from '#/queries/path-measure';
import { SpatialIndex } from '#/queries/spatial-index';

// --- [TYPES] ---------------------------------------------------------------------------

const Mark = Schema.TaggedUnion({ Fill: { path: Path, fillRule: Path.FillRule.pipe(Schema.withConstructorDefault(Effect.succeed('nonzero' as const))) }, Stroke: { path: Path, width: Box.Extent }, Disk: { center: Point, radius: Box.Extent } });

class HitTest {
    readonly #marks: readonly { readonly mark: number; readonly box: Box; readonly measure: (target: Point) => Pick<typeof HitTest.Hit.Type, 'point' | 'distance'> }[];
    readonly #tree: SpatialIndex;

    private constructor(marks: readonly (typeof Mark.Type)[]) {
        this.#marks = marks.flatMap((mark, index) =>
            measured(mark).pipe(
                Option.map((drawn) => ({ mark: index, ...drawn })),
                Option.toArray,
            ),
        );
        this.#tree = SpatialIndex.of(this.#marks.map(Struct.get('box')));
    }

    static readonly Mark = Mark;
    static readonly Hit = Schema.Struct({ mark: Schema.Natural, point: Point, distance: Box.Extent });

    static readonly of = Function.memoize((marks: readonly (typeof Mark.Type)[]): HitTest => new HitTest(marks));

    at(target: Point, tolerance = 0): readonly (typeof HitTest.Hit.Type)[] {
        return Array.sortWith(
            this.#tree
                .nearest(target, { maxDistance: tolerance })
                .map((item) => this.#hit(item, target))
                .filter(({ distance }) => distance <= tolerance),
            ({ mark }) => -mark,
            Number.Order,
        );
    }
    nearest(target: Point, maxDistance?: number): Option.Option<typeof HitTest.Hit.Type> {
        return Option.orElse(Array.head(this.at(target)), () => this.#tree.closest(target, (item) => this.#hit(item, target), maxDistance));
    }

    #hit(item: number, target: Point): typeof HitTest.Hit.Type {
        const { mark, measure } = Array.getUnsafe(this.#marks, item);
        return { mark, ...measure(target) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const boundary = (path: Path, target: Point, reach: number) => {
    const { point, distance } = Option.getOrElse(PathMeasure.of(path).closest(target), () => ({ point: target, distance: Infinity }));
    return { point, distance: Math.max(0, distance - reach) };
};

const measured = Mark.match({
    Fill: ({ path, fillRule }) => {
        const outline = path.close();
        const region = { paths: outline.toHandles(), fillRule };
        return Option.map(outline.bounds(), (box) => ({ box, measure: (target: Point) => (contains(region, Point.toTuple(target)) ? { point: target, distance: 0 } : boundary(outline, target, 0)) }));
    },
    Stroke: ({ path, width }) => Option.map(path.bounds(), (box) => ({ box: box.pad(width / 2), measure: (target: Point) => boundary(path, target, width / 2) })),
    Disk: ({ center, radius }) => Option.some({ box: Box.make({ x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius }), measure: (target: Point) => ({ point: center, distance: Math.max(0, Point.distance(center, target) - radius) }) }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { HitTest };
