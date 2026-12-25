import { Color } from '@rasm/color/color';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Effect, Function, Match, Option, Result, Schema, Struct } from 'effect';
import type { Xml } from 'effect/encoding';
import { IconTheme } from '#/rendering/theme';

// --- [TYPES] ---------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Paint = Schema.TaggedUnion({ Current: {}, Part: { name: IconTheme.PartName }, Fixed: { color: Color }, Server: { kind: Schema.Literals(['linearGradient', 'radialGradient', 'pattern', 'image']) } });

const Layer = Schema.TaggedUnion({ Fill: { region: Region, paint: Paint, opacity: Unit }, Stroke: { path: Path, stroke: Stroke, paint: Paint, opacity: Unit }, Text: { region: Region, paint: Paint, opacity: Unit } });

class Ink extends Schema.Class<Ink, { readonly brand: unique symbol }>('Ink')({ canvas: Box.NonEmpty, layers: Schema.Array(Layer), tolerance: Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(0))) }) {
    static readonly Paint = Paint;
    static readonly Layer = Layer;
    static readonly Metrics = Schema.Struct({ bounds: Box, centroid: Point, radius: Box.Extent });
    static readonly regionOf = Layer.match({ Fill: ({ region }) => region, Text: ({ region }) => region, Stroke: ({ path, stroke }) => stroke.outline(path) });

    get roundoff(): number {
        return Path.Tolerance.binary32(this.canvas.magnitude);
    }

    outline(): Region {
        return outlineOf(this);
    }
    metrics(): Option.Option<typeof Ink.Metrics.Type> {
        const outline = this.outline();
        return Option.all({ bounds: outline.bounds(), moments: outline.moments() }).pipe(Option.flatMap(({ bounds, moments: { centroid } }) => Option.map(outline.path.farthest(centroid), ({ distance }) => ({ bounds, centroid, radius: distance }))));
    }
    density(): number {
        return this.outline().area() / this.canvas.area;
    }

    outlineStrokes(): Ink {
        return mapStrokeLayers(this, ({ path, stroke, paint, opacity }) => Layer.cases.Fill.make({ region: stroke.outline(path), paint, opacity }));
    }
    mapStrokes(f: (stroke: Stroke) => Stroke): Ink {
        return mapStrokeLayers(this, Struct.evolve({ stroke: f }));
    }

    toSvg({ precision }: { readonly precision?: number } = {}): Xml.Element {
        return { name: 'svg', attributes: { xmlns: 'http://www.w3.org/2000/svg', viewBox: this.canvas.toViewBox() }, children: this.layers.map((layer) => element(layer, precision)) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const outlineOf = Function.memoize((ink: Ink): Region => Region.unionAll(ink.layers.map((layer) => Ink.regionOf(layer))));

const mapStrokeLayers = (ink: Ink, f: (layer: typeof Layer.cases.Stroke.Type) => typeof Layer.Type): Ink => Ink.make({ ...ink, layers: ink.layers.map((layer) => (Layer.guards.Stroke(layer) ? f(layer) : layer)) });

const paintAttributes = (property: 'fill' | 'stroke', paint: typeof Paint.Type): Record<string, string> => ({ [property]: paint._tag === 'Fixed' ? IconTheme.toRgba(paint.color) : 'currentColor', ...(paint._tag === 'Part' && { class: paint.name }) });

const element = (layer: typeof Layer.Type, precision: number | undefined): Xml.Element =>
    Match.value(layer).pipe(
        Match.tag('Stroke', ({ path, stroke, paint, opacity }) =>
            Result.match(encodeStroke(stroke), {
                onSuccess: (attributes) => ({ name: 'path', attributes: { d: path.toSvg({ digits: precision }), fill: 'none', ...paintAttributes('stroke', paint), ...attributes, opacity: `${opacity}` }, children: [] }),
                onFailure: () => element(Layer.cases.Fill.make({ region: stroke.outline(path), paint, opacity }), precision),
            }),
        ),
        Match.orElse(({ region, paint, opacity }) => ({ name: 'path', attributes: { d: region.path.toSvg({ digits: precision }), 'fill-rule': region.fillRule, ...paintAttributes('fill', paint), opacity: `${opacity}` }, children: [] })),
    );

const encodeStroke = Schema.encodeResult(Stroke.Attributes);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ink };
