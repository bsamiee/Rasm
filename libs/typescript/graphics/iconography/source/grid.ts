import { Box } from '@rasm/vector/box';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/point';
import { Region } from '@rasm/vector/region';
import { Array, Effect, Number, Option, Schema, Struct } from 'effect';
import { Ink } from '#/source/ink';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BINARY32_UNIT_ROUNDOFF = 2 ** -24;
const USVG_ARC_TOLERANCE = 0.1;

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Opacity = Ink.Layer.cases.Fill.fields.opacity;
const Ends = Schema.Struct({ cap: Path.Cap, join: Path.Join });

const Paint = Schema.TaggedUnion({
    Outline: {},
    Silhouette: { secondaryOpacity: Schema.OptionFromOptionalKey(Opacity) },
});

const Keyline = Schema.TaggedUnion({
    Circle: { center: Point, radius: Positive },
    Rect: { box: Box, radius: NonNegative },
});

const Finding = Schema.TaggedUnion({
    Canvas: { received: Box.Size },
    SafeArea: { ink: Box },
    StrokeWidth: { received: Schema.Finite },
    StrokeEnds: Ends.fields,
    OffSubdivision: { coordinate: Schema.Finite },
    Fill: {},
    Opacity: { received: Opacity },
    Text: {},
    Keyline: { overflow: NonNegative },
});

class Grid extends Schema.Class<Grid, { readonly brand: unique symbol }>('Grid')({
    canvas: Box.Size,
    padding: NonNegative,
    stroke: Schema.OptionFromOptionalKey(Schema.Struct({ width: Positive, ...Ends.fields })),
    subdivision: Schema.OptionFromOptionalKey(Positive),
    paint: Paint,
    keylines: Schema.Array(Keyline).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
}) {
    // --- [SCHEMAS]

    static readonly Paint = Paint;
    static readonly Keyline = Keyline;
    static readonly Finding = Finding;

    // --- [OPERATIONS]

    audit(ink: Ink): readonly (typeof Finding.Type)[] {
        const roundoff = ink.canvas.reach * BINARY32_UNIT_ROUNDOFF;
        const near = (received: number, stated: number, slack = roundoff) => Math.abs(received - stated) <= slack;
        const strokes = ink.layers.filter(Ink.Layer.guards.Stroke);
        const outline = ink.outline();
        return Array.dedupeWith(
            [
                ...(sameSize(ink.canvas.size, this.canvas) ? [] : [Finding.cases.Canvas.make({ received: ink.canvas.size })]),
                ...Option.toArray(outline.bounds())
                    .filter(
                        (bounds) =>
                            !Box.make({ x: ink.canvas.x, y: ink.canvas.y, ...this.canvas })
                                .pad(USVG_ARC_TOLERANCE - this.padding)
                                .containsBox(bounds),
                    )
                    .map((bounds) => Finding.cases.SafeArea.make({ ink: bounds })),
                ...Option.toArray(this.stroke).flatMap(({ width, ...ends }) =>
                    strokes.flatMap(({ stroke }) => [...(near(stroke.width, width) ? [] : [Finding.cases.StrokeWidth.make({ received: stroke.width })]), ...(sameEnds(stroke, ends) ? [] : [Finding.cases.StrokeEnds.make({ cap: stroke.cap, join: stroke.join })])]),
                ),
                ...Option.toArray(this.subdivision).flatMap((step) =>
                    strokes
                        .flatMap(({ path }) => path.toPolygons().flat())
                        .flatMap(({ x, y }) => [
                            { coordinate: x, offset: x - ink.canvas.x },
                            { coordinate: y, offset: y - ink.canvas.y },
                        ])
                        .filter(({ offset }) => !near(offset, Math.round(offset / step) * step))
                        .map(({ coordinate }) => Finding.cases.OffSubdivision.make({ coordinate })),
                ),
                ...Paint.match(this.paint, {
                    Outline: () => ink.layers.filter(Ink.Layer.guards.Fill).map(() => Finding.cases.Fill.make({})),
                    Silhouette: ({ secondaryOpacity }) => ink.layers.filter(({ opacity }) => ![1, ...Option.toArray(secondaryOpacity)].some((stated) => near(opacity, stated, BINARY32_UNIT_ROUNDOFF))).map(({ opacity }) => Finding.cases.Opacity.make({ received: opacity })),
                }),
                ...ink.layers.filter(Ink.Layer.guards.Text).map(() => Finding.cases.Text.make({})),
                ...Array.match(this.keylines, {
                    onEmpty: () => [],
                    onNonEmpty: (keylines) => (keylines.some((keyline) => regionOf(keyline, USVG_ARC_TOLERANCE).covers(outline)) ? [] : [Finding.cases.Keyline.make({ overflow: Number.ReducerMin.combineAll(Array.map(keylines, (keyline) => outline.combine(regionOf(keyline, 0), 'difference').area())) })]),
                }),
            ],
            sameFinding,
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sameSize = Schema.toEquivalence(Box.Size);
const sameEnds = Schema.toEquivalence(Ends);
const sameFinding = Schema.toEquivalence(Finding);

const regionOf = (keyline: typeof Keyline.Type, grown: number): Region =>
    Region.of(
        Path.fromShape(
            Keyline.match(keyline, {
                Circle: ({ center, radius }) => Path.Shape.cases.Circle.make({ cx: center.x, cy: center.y, r: radius + grown }),
                Rect: ({ box, radius }) => Path.Shape.cases.Rect.make({ ...Struct.pick(box.pad(grown), Struct.keys(Box.fields)), rx: radius + grown, ry: radius + grown }),
            }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Grid };
