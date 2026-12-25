import { Color } from '@rasm/color/color';
import type { Face } from '@rasm/harfbuzz/face';
import { ColorPaletteFlags } from '@rasm/harfbuzz/types';
import { Array, Data, Match, Number, Option, Predicate, Record } from 'effect';
import type { FontNames } from '#/font/names';

// --- [VALUES] --------------------------------------------------------------------------

const USABLE = { light: ColorPaletteFlags.USABLE_WITH_LIGHT_BACKGROUND, dark: ColorPaletteFlags.USABLE_WITH_DARK_BACKGROUND } as const;
const CHANNEL = 0xff;

// --- [TYPES] ---------------------------------------------------------------------------

type Selection = { readonly base?: number | keyof typeof USABLE; readonly overrides?: ReadonlyMap<number, Color>; readonly mix?: never } | { readonly mix: Array.NonEmptyReadonlyArray<{ readonly palette: Selection; readonly weight?: number }>; readonly method?: Omit<NonNullable<Parameters<Color['mix']>[1]>, 'ratio'> };

class FontPalettes extends Data.Class<{ readonly palettes: readonly { readonly name: Option.Option<string>; readonly colors: readonly Color[]; readonly usable: Record<keyof typeof USABLE, boolean> }[]; readonly entries: readonly { readonly name: Option.Option<string> }[] }> {
    static readonly of = (handle: Face, names: FontNames) => {
        const palettes = handle.getColorPalettes();
        return new FontPalettes({
            palettes: palettes.map(({ nameId, colors, flags }) => ({ name: names.findById(nameId), colors: colors.map(({ red, green, blue, alpha }) => Color.of(Color.gamuts.sRGB.space, [red / CHANNEL, green / CHANNEL, blue / CHANNEL], alpha / CHANNEL)), usable: Record.map(USABLE, (flag) => (flags & flag) !== 0) })),
            entries: palettes.slice(0, 1).flatMap(({ colors }) => colors.map(({ nameId }) => ({ name: names.findById(nameId) }))),
        });
    };

    select(selection: Selection = {}): readonly Color[] {
        return Match.value(selection).pipe(
            Match.when({ mix: Match.defined }, ({ mix, method }) => {
                const totalWeight = Number.sumAll(mix.flatMap(({ weight }) => Array.fromNullishOr(weight).map(Color.clampUnit)));
                const omitted = mix.filter(({ weight }) => weight === undefined).length;
                const weighted = Array.map(mix, ({ palette, weight = Color.clampUnit(1 - totalWeight) / omitted }) => ({ colors: this.select(palette), weight: Color.clampUnit(weight) }));
                const mixed = Array.reduce(Array.tailNonEmpty(weighted), Array.headNonEmpty(weighted), (from, into) => {
                    const weight = from.weight + into.weight;
                    const ratio = Option.getOrElse(Number.divide(into.weight, weight), () => 0.5);
                    return { weight, colors: Array.zipWith(from.colors, into.colors, (start, end) => start.mix(end, { ...method, ratio })) };
                });
                return mixed.colors.map((color) => color.withAlpha((color.alpha ?? 0) * Math.min(1, mixed.weight)));
            }),
            Match.orElse(({ base = 0, overrides = new Map<number, Color>() }) =>
                Array.findFirst(this.palettes, ({ usable }, index) => (Predicate.isNumber(base) ? index === base : usable[base])).pipe(
                    Option.orElse(() => Array.head(this.palettes)),
                    Option.map(({ colors }) => colors.map((color, entry) => overrides.get(entry) ?? color)),
                    Option.getOrElse(Array.empty<Color>),
                ),
            ),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontPalettes };
