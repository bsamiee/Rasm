import colorSpace from 'color-space';
import { visible } from 'color-space/util';
import { whitepoint } from 'color-space/whitepoints.js';
import { spaces, uv, xy } from 'colorjs.io/fn';
import { getWhite } from 'colorjs.io/src/adapt.js';
import { Number, Option, Record, Schema, Struct } from 'effect';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

class Chromaticity extends Schema.Class<Chromaticity, { readonly brand: unique symbol }>('Chromaticity')({ x: Schema.Finite, y: Schema.Finite.check(Schema.isGreaterThan(0)), luminance: Schema.Finite }) {
    static readonly Illuminant = Schema.Literals(Struct.keys(whitepoint[2]).filter((name) => Record.has(whitepoint[10], name))).pipe(Schema.brand('Illuminant'));

    static readonly of = (color: Color): Chromaticity => {
        const [x, y, z] = color.components(spaces.XYZ_D65);
        const [cx, cy] = xy({ space: spaces.XYZ_D65, coords: y > 0 && x + y + z > 0 ? [x, y, z] : getWhite('D65'), alpha: 1 });
        return Chromaticity.make({ x: cx, y: cy, luminance: y });
    };

    static readonly fromIlluminant = (illuminant: typeof Chromaticity.Illuminant.Type, observer: keyof typeof whitepoint = 2): Chromaticity => Chromaticity.#fromXyz100(Struct.get(whitepoint[observer], illuminant));

    static readonly fromTemperature = (cct: number, duv = 0): Option.Option<Chromaticity> => Chromaticity.#fromFinite(colorSpace['cct-duv'].xyz(cct, duv));

    static readonly fromWavelength = (nanometers: number): Option.Option<Chromaticity> => Chromaticity.#fromFinite(colorSpace.wavelength.xyz(nanometers));

    static readonly #fromXyz100 = ([x = 0, y = 0, z = 0]: readonly number[]): Chromaticity => Chromaticity.make({ x: x / (x + y + z), y: y / (x + y + z), luminance: y / 100 });

    static readonly #fromFinite = (stimulus: readonly number[]) =>
        Option.map(
            Option.liftPredicate(stimulus, ([x = 0, y = 0, z = 0]) => Number.Number.isFinite(x + y + z) && y > 0 && x + y + z > 0),
            Chromaticity.#fromXyz100,
        );

    get uv(): readonly [number, number] {
        return uv(this.toColor(1).toPlain());
    }

    temperature(): { readonly cct: number; readonly duv: number } {
        const [cct = Number.Number.NaN, duv = Number.Number.NaN] = colorSpace.xyz['cct-duv'](...this.#xyz100());
        return { cct, duv };
    }

    wavelength(): number {
        return colorSpace.xyz.wavelength(...this.#xyz100())[0] ?? Number.Number.NaN;
    }

    isVisible(): boolean {
        return visible('xyz', this.#xyz100());
    }

    toColor(luminance = this.luminance): Color {
        return Color.of(spaces.XYZ_D65, [(this.x / this.y) * luminance, luminance, ((1 - this.x - this.y) / this.y) * luminance]);
    }

    #xyz100(): [number, number, number] {
        return [(this.x / this.y) * 100, 100, ((1 - this.x - this.y) / this.y) * 100];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Chromaticity };
