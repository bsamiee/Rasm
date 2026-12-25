import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Array, Effect, Number, Option, Schema, Struct } from 'effect';
import { Ink } from '#/rendering/ink';

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const Opacity = Ink.Layer.cases.Fill.fields.opacity;
const Ends = Schema.Struct({ cap: Path.Cap, join: Path.Join });

const Style = Schema.TaggedUnion({ Outline: {}, Silhouette: { secondaryOpacity: Schema.OptionFromOptionalKey(Opacity) } });

const Keyline = Schema.TaggedUnion({ Circle: { center: Point, radius: Positive }, Rect: { box: Box, radius: Box.Extent } });

const Finding = Schema.TaggedUnion({ Canvas: { received: Box.Size }, SafeArea: { ink: Box }, StrokeWidth: { received: Schema.Finite }, StrokeEnds: Ends.fields, OffSubdivision: { coordinate: Schema.Finite }, Fill: {}, Opacity: { received: Opacity }, Text: {}, Keyline: { overflow: Box.Extent } });

class IconGrid extends Schema.Class<IconGrid, { readonly brand: unique symbol }>('IconGrid')({
    canvas: Box.Size,
    padding: Box.Extent,
    stroke: Schema.OptionFromOptionalKey(Schema.Struct({ width: Positive, ...Ends.fields })),
    subdivision: Schema.OptionFromOptionalKey(Positive),
    style: Style,
    keylines: Schema.Array(Keyline).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
}) {
    static readonly Style = Style;
    static readonly Keyline = Keyline;
    static readonly Finding = Finding;

    verify(ink: Ink): readonly (typeof Finding.Type)[] {
        const isNear = (received: number, expected: number, slack = ink.roundoff) => Math.abs(received - expected) <= slack;
        const strokes = ink.layers.filter(Ink.Layer.guards.Stroke);
        const outline = ink.outline();
        return Array.dedupeWith(
            [
                ...(sameSize(ink.canvas.size, this.canvas) ? [] : [Finding.cases.Canvas.make({ received: ink.canvas.size })]),
                ...Option.toArray(outline.bounds())
                    .filter(
                        (bounds) =>
                            !Box.make({ x: ink.canvas.x, y: ink.canvas.y, ...this.canvas })
                                .pad(ink.tolerance - this.padding)
                                .containsBox(bounds),
                    )
                    .map((bounds) => Finding.cases.SafeArea.make({ ink: bounds })),
                ...Option.toArray(this.stroke).flatMap(({ width, ...ends }) =>
                    strokes.flatMap(({ stroke }) => [...(isNear(stroke.width, width) ? [] : [Finding.cases.StrokeWidth.make({ received: stroke.width })]), ...(sameEnds(stroke, ends) ? [] : [Finding.cases.StrokeEnds.make({ cap: stroke.cap, join: stroke.join })])]),
                ),
                ...Option.toArray(this.subdivision).flatMap((step) =>
                    strokes
                        .flatMap(({ path }) => path.toPolygons().flat())
                        .flatMap(({ x, y }) => [
                            { coordinate: x, offset: x - ink.canvas.x },
                            { coordinate: y, offset: y - ink.canvas.y },
                        ])
                        .filter(({ offset }) => !isNear(offset, Math.round(offset / step) * step))
                        .map(({ coordinate }) => Finding.cases.OffSubdivision.make({ coordinate })),
                ),
                ...Style.match(this.style, {
                    Outline: () => ink.layers.filter(Ink.Layer.guards.Fill).map(() => Finding.cases.Fill.make({})),
                    Silhouette: ({ secondaryOpacity }) => ink.layers.filter(({ opacity }) => ![1, ...Option.toArray(secondaryOpacity)].some((expected) => isNear(opacity, expected, Path.Tolerance.binary32(1)))).map(({ opacity }) => Finding.cases.Opacity.make({ received: opacity })),
                }),
                ...ink.layers.filter(Ink.Layer.guards.Text).map(() => Finding.cases.Text.make({})),
                ...Array.match(this.keylines, {
                    onEmpty: () => [],
                    onNonEmpty: (keylines) => (keylines.some((keyline) => regionOf(keyline, ink.tolerance).covers(outline)) ? [] : [Finding.cases.Keyline.make({ overflow: Number.ReducerMin.combineAll(Array.map(keylines, (keyline) => outline.combine(regionOf(keyline, 0), 'difference').area())) })]),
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

const regionOf = (keyline: typeof Keyline.Type, margin: number): Region =>
    Region.of(
        Path.fromShape(
            Keyline.match(keyline, { Circle: ({ center, radius }) => Path.Shape.cases.Circle.make({ cx: center.x, cy: center.y, r: radius + margin }), Rect: ({ box, radius }) => Path.Shape.cases.Rect.make({ ...Struct.pick(box.pad(margin), Struct.keys(Box.fields)), rx: radius + margin, ry: radius + margin }) }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconGrid };
