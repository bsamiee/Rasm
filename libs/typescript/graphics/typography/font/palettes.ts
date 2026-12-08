import { Color } from '@rasm/color/color';
import { Array, Match, Option, Record, Schema } from 'effect';
import type { Face } from 'harfbuzzjs';
import { ColorPaletteFlags } from 'harfbuzzjs/constants';
import type { Names } from '#/font/names';

// --- [CONSTANTS] -----------------------------------------------------------------------

const USABLE = { light: ColorPaletteFlags.USABLE_WITH_LIGHT_BACKGROUND, dark: ColorPaletteFlags.USABLE_WITH_DARK_BACKGROUND } as const;
const CHANNEL = 0xff;

// --- [MODELS] --------------------------------------------------------------------------

class Palettes extends Schema.Class<Palettes, { readonly brand: unique symbol }>('Palettes')({
    palettes: Schema.Array(
        Schema.Struct({
            name: Schema.OptionFromOptionalKey(Schema.String),
            colors: Schema.Array(Schema.Struct({ color: Color, name: Schema.OptionFromOptionalKey(Schema.String) })),
            usable: Schema.Struct(Record.map(USABLE, () => Schema.Boolean)),
        }),
    ),
}) {
    static readonly of = (handle: Face, names: Names) =>
        Palettes.make({
            palettes: handle.getColorPalettes().map((palette) => ({
                name: names.findById(palette.nameId),
                colors: palette.colors.map(({ red, green, blue, alpha, nameId }) => ({ color: Color.of(Color.gamuts.sRGB.space, [red / CHANNEL, green / CHANNEL, blue / CHANNEL], alpha / CHANNEL), name: names.findById(nameId) })),
                usable: Record.map(USABLE, (flag) => (palette.flags & flag) !== 0),
            })),
        });

    select(base: number | keyof typeof USABLE, overrides: ReadonlyMap<number, Color> = new Map()) {
        const based = Match.value(base).pipe(
            Match.when(Match.number, (index) => Array.get(this.palettes, index)),
            Match.orElse((background) => Array.findFirst(this.palettes, ({ usable }) => usable[background])),
        );
        return Option.orElse(based, () => Array.head(this.palettes)).pipe(
            Option.map(({ colors }) => colors.map(({ color }, entry) => overrides.get(entry) ?? color)),
            Option.getOrElse(Array.empty<Color>),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Palettes };
