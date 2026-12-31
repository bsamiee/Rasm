import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Data, Option, Schema, Struct } from 'effect';
import type { FontFace } from '#/font/face';
import type { FontInstance } from '#/font/instance';

// --- [TYPES] ---------------------------------------------------------------------------

type Item = Data.TaggedEnum<{ Glyphs: { readonly font: FontInstance; readonly text: string; readonly glyphs: readonly { readonly glyph: number; readonly cluster: number; readonly x: number; readonly y: number; readonly scale: Point }[] }; Rule: { readonly box: Box }; Shape: { readonly path: Path } }>;
const Item = Data.taggedEnum<Item>();

const Instance = Schema.Struct({ postscriptName: Schema.optionalKey(Schema.String), coordinates: Schema.Record(Schema.String, Schema.Finite), synthesis: Schema.Struct({ bold: Schema.Boolean, slant: Schema.Finite }) });

class Drawing extends Data.Class<{ readonly items: readonly Item[] }> {
    static readonly Item = Item;
    static readonly Json = Schema.Array(Schema.TaggedUnion({ Glyphs: { font: Instance, text: Schema.String, glyphs: Schema.Array(Schema.Struct({ glyph: Schema.Natural, cluster: Schema.Natural, x: Schema.Finite, y: Schema.Finite, scale: Point })) }, Rule: { box: Box }, Shape: { path: Path.Svg } }));

    static readonly empty = new Drawing({ items: [] });
    static readonly concat = (...drawings: readonly Drawing[]) => new Drawing({ items: drawings.flatMap(Struct.get('items')) });

    static readonly fromJson = (items: typeof Drawing.Json.Type, open: (font: typeof Instance.Type) => FontFace) =>
        new Drawing({ items: items.map((item) => (item._tag === 'Glyphs' ? Item.Glyphs({ ...item, font: open(item.font).at({ variations: item.font.coordinates, opticalSizing: 'none' }, item.font.synthesis) }) : item)) });

    place(origin: Point, y: 'up' | 'down' = 'up') {
        const sign = { up: 1, down: -1 }[y];
        const movePoint = (point: Point) => Point.of(origin.x + point.x, origin.y + sign * point.y);
        return new Drawing({
            items: this.items.map(
                Item.$match({
                    Glyphs: (item) => Item.Glyphs({ ...item, glyphs: item.glyphs.map((glyph) => ({ ...glyph, ...movePoint(Point.of(glyph.x, glyph.y)), scale: Point.of(glyph.scale.x, sign * glyph.scale.y) })) }),
                    Rule: ({ box }) => Item.Rule({ box: Box.fromBounds({ minX: origin.x + box.minX, maxX: origin.x + box.maxX, minY: origin.y + sign * box.minY, maxY: origin.y + sign * box.maxY }) }),
                    Shape: ({ path }) => Item.Shape({ path: path.map(movePoint) }),
                }),
            ),
        });
    }

    outline() {
        return Path.concat(
            ...this.items.flatMap(Item.$match({ Glyphs: ({ font, glyphs }) => glyphs.map(({ glyph, x, y, scale }) => font.outline(glyph).map((point) => Point.of(x + point.x * scale.x, y + point.y * scale.y))), Rule: ({ box }) => [Path.fromShape(Path.Shape.cases.Rect.make(box))], Shape: ({ path }) => [path] })),
        );
    }

    toJSON(): (typeof Drawing.Json)['Encoded'] {
        return encode(this.items.map((item) => (Item.$is('Glyphs')(item) ? { ...item, font: { ...Option.match(item.font.face.postscriptName, { onNone: () => ({}), onSome: (postscriptName) => ({ postscriptName }) }), ...Struct.pick(item.font, ['coordinates', 'synthesis']) } } : item)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = Schema.encodeSync(Drawing.Json);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Drawing };
