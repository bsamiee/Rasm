import { Color } from '@rasm/color/color';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Effect, Option, Schema, Struct } from 'effect';
import type { Ink } from '#/rendition/ink';
import type { Master } from '#/source/master';

// --- [TYPES] ---------------------------------------------------------------------------

type Frame = typeof FrameUnion.Type;
type Fit = typeof Fit.Type;
type Viewport = { readonly viewBox: Box; readonly size: Box['size']; readonly background: Option.Option<Color>; readonly placement: Option.Option<{ readonly scale: number; readonly origin: Point; readonly fit: Fit }> };
type Canvas = Pick<Viewport, 'viewBox' | 'size'>;

// --- [MODELS] --------------------------------------------------------------------------

const Pixels = Schema.Int.check(Schema.isGreaterThan(0));
const Padding = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0), Schema.isLessThan(1 / 2));
const Fit = Schema.TaggedUnion({
    Exact: {},
    Snapped: { minimum: Pixels.pipe(Schema.withDecodingDefaultKey(Effect.succeed(1)), Schema.withConstructorDefault(Effect.succeed(1))) },
});
const EXACT = Fit.cases.Exact.make({});
const Raster = { width: Pixels, background: Schema.optionalKey(Color.FromInput), fit: Fit.pipe(Schema.withDecodingDefaultKey(Effect.succeed(EXACT)), Schema.withConstructorDefault(Effect.succeed(EXACT))) };
const FrameUnion = Schema.TaggedUnion({
    Intrinsic: {},
    PixelGrid: Raster,
    OpticalPad: { ...Raster, padding: Padding },
    Contain: { ...Raster, height: Pixels, padding: Padding.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))) },
    Inscribed: { ...Raster, radius: Schema.Finite.check(Schema.isGreaterThan(0), Schema.isLessThanOrEqualTo(1 / 2)) },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const around = (center: Point, side: number): Box => Box.centered(Box.make({ ...center, width: 0, height: 0 }), side);

const placed = ({ background, fit }: { readonly background?: Color; readonly fit: Fit }, { viewBox, size }: Canvas): Viewport => ({ viewBox, size, background: Option.fromUndefinedOr(background), placement: Option.some({ scale: size.width / viewBox.width, origin: Point.of(viewBox.x, viewBox.y), fit }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Frame = Object.assign(FrameUnion, {
    Fit,
    targetWidth: (frame: Frame): Option.Option<number> =>
        FrameUnion.match(frame, {
            Intrinsic: () => Option.none(),
            PixelGrid: ({ width }) => Option.some(width),
            OpticalPad: ({ width, padding }) => Option.some(width * (1 - 2 * padding)),
            Contain: ({ width, height, padding }) => Option.some(Math.min(width, height) * (1 - 2 * padding)),
            Inscribed: ({ width, radius }) => Option.some(2 * radius * width),
        }),
    square: (master: Master, size: number, fit: Fit = EXACT): Frame => (master.size.width === master.size.height ? FrameUnion.cases.PixelGrid.make({ width: size, fit }) : FrameUnion.cases.Contain.make({ width: size, height: size, fit })),
    viewport: <E, R>(frame: Frame, { viewBox, size }: Canvas, ink: Effect.Effect<Option.Option<typeof Ink.Extent.Type>, E, R>): Effect.Effect<Viewport, E, R> => {
        const extent = Effect.map(
            ink,
            Option.getOrElse((): typeof Ink.Extent.Type => ({ bounds: viewBox, centroid: viewBox.center, radius: Math.hypot(viewBox.width, viewBox.height) / 2 })),
        );
        return FrameUnion.match(frame, {
            Intrinsic: () => Effect.succeed({ viewBox, size, background: Option.none(), placement: Option.none() }),
            PixelGrid: (grid) => {
                const longest = Math.max(size.width, size.height);
                const scale = grid.width / longest;
                return Effect.succeed(placed(grid, scale >= 1 ? { viewBox: Box.centered(viewBox, (Math.max(viewBox.width, viewBox.height) * grid.width) / (longest * Math.floor(scale))), size: { width: grid.width, height: grid.width } } : { viewBox, size: { width: size.width * scale, height: size.height * scale } }));
            },
            OpticalPad: (pad) => Effect.map(extent, ({ bounds, centroid }) => placed(pad, { viewBox: around(centroid, (2 * Math.max(centroid.x - bounds.minX, bounds.maxX - centroid.x, centroid.y - bounds.minY, bounds.maxY - centroid.y)) / (1 - 2 * pad.padding)), size: { width: pad.width, height: pad.width } })),
            Contain: (contain) => {
                const inset = 2 * contain.padding * Math.min(contain.width, contain.height);
                const scale = Math.min((contain.width - inset) / viewBox.width, (contain.height - inset) / viewBox.height);
                return Effect.succeed(placed(contain, { viewBox: Box.centered(viewBox, contain.width / scale, contain.height / scale), size: Struct.pick(contain, ['width', 'height']) }));
            },
            Inscribed: (inscribed) => Effect.map(extent, ({ centroid, radius }) => placed(inscribed, { viewBox: around(centroid, radius / inscribed.radius), size: { width: inscribed.width, height: inscribed.width } })),
        });
    },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Frame };
