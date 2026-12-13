import { type LutTable, apply, cube, table, verify } from 'color-space/lut';
import { type ColorSpace, type PlainColorObject, type RGBColorSpace, to } from 'colorjs.io/fn';
import { Predicate, Record, Result, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { Raster } from '#/image/raster';

// --- [MODELS] --------------------------------------------------------------------------

class Lut extends Schema.Class<Lut, { readonly brand: unique symbol }>('Lut')({
    input: Color.fields.space,
    output: Color.fields.space,
    lattice: Schema.declare((value: unknown): value is LutTable => Predicate.hasProperty(value, 'data') && value.data instanceof Float64Array),
    deviation: Schema.Struct({ median: Schema.Finite, max: Schema.Finite }),
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (transform: (color: Color) => Color, { input, output, ...sampling }: Pick<NonNullable<Parameters<typeof table>[2]>, 'size' | 'shaper'> & { readonly input: RGBColorSpace; readonly output: RGBColorSpace }): Result.Result<Lut, ColorError> =>
        Result.try({
            try: () => {
                const lattice = table(
                    {
                        name: input.id,
                        range: rangeOf(input),
                        [output.id]: (r: number, g: number, b: number) =>
                            transform(Color.of(input, [r, g, b]))
                                .to(output)
                                .coords.map((coord) => coord ?? Number.NaN),
                    },
                    { name: output.id, range: rangeOf(output) },
                    { ...sampling, dims: 3 },
                );
                return Lut.make({ input, output, lattice, deviation: Struct.pick(verify(lattice), Struct.keys(Lut.fields.deviation.fields)) });
            },
            catch: ColorError.from({ _tag: 'Domain' }, `${input.id} to ${output.id}`),
        });

    // --- [CONVERSIONS]

    apply(input: Color): Color;
    apply(input: Raster): Raster;
    apply(input: Color | Raster): Color | Raster {
        const sample = (plain: PlainColorObject): PlainColorObject => {
            const [r = 0, g = 0, b = 0] = apply(
                this.lattice,
                to(plain, this.input).coords.map((coord) => coord ?? 0),
            );
            return { space: this.output, coords: [r, g, b], alpha: plain.alpha };
        };
        return isRaster(input) ? input.map(this.output, sample) : Color.fromPlain(sample(input.toPlain()));
    }

    toCube(options: Pick<NonNullable<Parameters<typeof cube>[2]>, 'title'> = {}): string {
        const { from, size, dims, shaperSize = false } = this.lattice;
        return cube(from, this.lattice.to, { ...options, size, dims, shaper: shaperSize });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const rangeOf = (space: ColorSpace) => Record.values(space.coords).map(({ range = [-Infinity, Infinity] }) => range);

const isRaster = Schema.is(Raster);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Lut };
