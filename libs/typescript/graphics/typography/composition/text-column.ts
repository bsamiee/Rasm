import { Array, Option, Order, Schema, Struct } from 'effect';
import type { ShapedText } from '#/shaping/shaped-text';
import type { TextStyle } from '#/text/style';

// --- [MODELS] --------------------------------------------------------------------------

class TextColumn extends Schema.Class<TextColumn, { readonly brand: unique symbol }>('TextColumn')({ baselines: Schema.Finite.pipe(Schema.Array, Schema.Array), height: Schema.Finite }) {
    static readonly of = (paragraphs: readonly { readonly lines: readonly Pick<ShapedText, 'extents'>[]; readonly settings: Pick<TextStyle, 'leading' | 'computeLineHeight'> }[]) => {
        const [bottom, baselines] = Array.mapAccum(paragraphs, Option.none<{ readonly baseline: number; readonly descent: number; readonly space: number }>(), (above, { lines, settings }) => {
            const [last, placed] = Array.mapAccum(
                lines,
                Option.map(above, (edge) => ({ ...edge, space: edge.space + settings.leading.before })),
                (previous, { extents }) => {
                    const [ascent, descent] = Option.match(extents, { onNone: () => [0, 0] as const, onSome: ({ maxY, minY }) => [maxY, -minY] as const });
                    const baseline = Option.match(previous, { onNone: () => ascent, onSome: (edge) => edge.baseline + edge.space + settings.computeLineHeight(1, { descent: edge.descent, ascent }) });
                    return [Option.some({ baseline, descent, space: 0 }), baseline] as const;
                },
            );
            return [Option.map(last, (edge) => ({ ...edge, space: edge.space + settings.leading.after })), placed] as const;
        });
        return TextColumn.make({ baselines, height: Option.match(bottom, { onNone: () => 0, onSome: ({ baseline, descent }) => baseline + descent }) });
    };
    static readonly rows = (rows: readonly Array.NonEmptyReadonlyArray<TextColumn>[]) => {
        const [height, tops] = Array.mapAccum(rows, 0, (top, cells) => {
            const tallest = Array.max(Array.map(cells, Struct.get('height')), Order.Number);
            return [top + tallest, { top, height: tallest }] as const;
        });
        return { rows: tops, height };
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextColumn };
