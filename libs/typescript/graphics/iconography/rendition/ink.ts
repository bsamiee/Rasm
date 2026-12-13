import { Color } from '@rasm/color/color';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Function, Match, Number, Option, Result, Schema, Struct } from 'effect';
import type { Xml } from 'effect/encoding';
import { Theme } from '#/rendition/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CURRENT_COLOR = 'currentColor';

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Paint = Schema.TaggedUnion({
    Current: {},
    Part: { name: Theme.Finding.cases.Contrast.fields.part.value },
    Fixed: { color: Color },
    Server: { kind: Schema.Literals(['linearGradient', 'radialGradient', 'pattern']) },
});

const Layer = Schema.TaggedUnion({
    Fill: { region: Region, paint: Paint, opacity: Unit },
    Stroke: { path: Path, stroke: Stroke, paint: Paint, opacity: Unit },
    Text: { region: Region, paint: Paint, opacity: Unit },
});

class Extent extends Schema.Opaque<Extent>()(Schema.Struct({ bounds: Box, centroid: Point, radius: Box.Extent })) {}

class Ink extends Schema.Class<Ink, { readonly brand: unique symbol }>('Ink')({
    canvas: Box.check(Schema.makeFilter((box) => !box.isEmpty, { expected: 'canvas of positive width and height' })),
    layers: Schema.Array(Layer),
}) {
    // --- [SCHEMAS]

    static readonly Paint = Paint;
    static readonly Layer = Layer;
    static readonly Extent = Extent;

    // --- [MEASUREMENTS]

    outline(): Region {
        return outlined(this);
    }
    extent(): Option.Option<Extent> {
        const outline = this.outline();
        return Option.all({ bounds: outline.bounds(), moments: outline.moments() }).pipe(
            Option.map(({ bounds, moments: { centroid } }) => ({
                bounds,
                centroid,
                radius: Number.ReducerMax.combineAll(
                    outline.path
                        .flatten(Path.Tolerance.binary32(bounds.reach))
                        .toPolygons()
                        .flat()
                        .map((point) => Point.distance(centroid, point)),
                ),
            })),
        );
    }
    density(): number {
        return this.outline().area() / this.canvas.area;
    }

    // --- [TRANSFORMS]

    filled(): Ink {
        return strokesMapped(this, ({ path, stroke, paint, opacity }) => Layer.cases.Fill.make({ region: stroke.outline(path), paint, opacity }));
    }
    mapStrokes(f: (stroke: Stroke) => Stroke): Ink {
        return strokesMapped(this, Struct.evolve({ stroke: f }));
    }

    // --- [SERIALIZATION]

    toSvg({ precision }: { readonly precision?: number } = {}): Xml.Element {
        return { name: 'svg', attributes: { xmlns: 'http://www.w3.org/2000/svg', viewBox: this.canvas.toViewBox() }, children: this.layers.map((layer) => element(layer, precision)) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const outlined = Function.memoize((ink: Ink): Region =>
    Region.unionAll(
        ink.layers.map(
            Match.type<typeof Layer.Type>().pipe(
                Match.tag('Stroke', ({ path, stroke }) => stroke.outline(path)),
                Match.orElse(({ region }) => region),
            ),
        ),
    ),
);

const strokesMapped = (ink: Ink, f: (layer: typeof Layer.cases.Stroke.Type) => typeof Layer.Type): Ink =>
    Ink.make({
        canvas: ink.canvas,
        layers: ink.layers.map((layer): typeof Layer.Type =>
            Match.value(layer).pipe(
                Match.tag('Stroke', f),
                Match.orElse((other) => other),
            ),
        ),
    });

const painted = (property: 'fill' | 'stroke', paint: typeof Paint.Type): Record<string, string> =>
    Match.value(paint).pipe(
        Match.tag('Part', ({ name }) => ({ [property]: CURRENT_COLOR, class: name })),
        Match.tag('Fixed', ({ color }) => ({ [property]: Theme.paint(color) })),
        Match.orElse(() => ({ [property]: CURRENT_COLOR })),
    );

const element = (layer: typeof Layer.Type, precision: number | undefined): Xml.Element =>
    Match.value(layer).pipe(
        Match.tag('Stroke', ({ path, stroke, paint, opacity }) =>
            Result.match(encodeStroke(stroke), {
                onSuccess: (attributes) => ({ name: 'path', attributes: { d: path.toSvg(precision), fill: 'none', ...painted('stroke', paint), ...attributes, opacity: `${opacity}` }, children: [] }),
                onFailure: () => element(Layer.cases.Fill.make({ region: stroke.outline(path), paint, opacity }), precision),
            }),
        ),
        Match.orElse(({ region, paint, opacity }) => ({ name: 'path', attributes: { d: region.path.toSvg(precision), 'fill-rule': region.fillRule, ...painted('fill', paint), opacity: `${opacity}` }, children: [] })),
    );

const encodeStroke = Schema.encodeResult(Stroke.Attributes);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ink };
