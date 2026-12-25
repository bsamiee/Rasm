import { type LutTable, apply, table, verify } from 'color-space/lut';
import type { ColorSpace, PlainColorObject, RGBColorSpace } from 'colorjs.io/fn';
import { Array, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { Raster } from '#/image/raster';

// --- [VALUES] --------------------------------------------------------------------------

const HEADERS: Record.ReadonlyRecord<string, number> = { LUT_1D_SIZE: 1, LUT_3D_SIZE: 1, LUT_1D_INPUT_RANGE: 2, LUT_3D_INPUT_RANGE: 2, DOMAIN_MIN: 3, DOMAIN_MAX: 3 };

// --- [TYPES] ---------------------------------------------------------------------------

type Ends = { readonly input: RGBColorSpace; readonly output: RGBColorSpace };

class Lut extends Schema.Class<Lut, { readonly brand: unique symbol }>('Lut')({
    input: Color.fields.space,
    output: Color.fields.space,
    lattice: Schema.declare((value: unknown): value is LutTable => Predicate.hasProperty(value, 'data') && value.data instanceof Float64Array),
    title: Schema.optionalKey(Schema.String),
    deviation: Schema.optionalKey(Schema.Struct({ median: Schema.Finite, max: Schema.Finite })),
}) {
    static readonly of = (transform: (color: Color) => Color, { input, output, ...sampling }: NonNullable<Parameters<typeof table>[2]> & Ends): Result.Result<Lut, ColorError> =>
        Result.try({
            try: () => {
                const sampleTransform = (r: number, g: number, b: number) =>
                    transform(Color.of(input, [r, g, b]))
                        .to(output)
                        .coords.map((coord) => coord ?? Number.NaN);
                const lattice = table({ name: input.id, range: rangeOf(input), [output.id]: sampleTransform }, { name: output.id, range: rangeOf(output) }, sampling);
                return Lut.make({ input, output, lattice, deviation: Struct.pick(verify(lattice), ['median', 'max']) });
            },
            catch: ColorError.from({ _tag: 'Domain' }, `${input.id} to ${output.id}`),
        });

    static readonly fromCube = (text: string, { input, output }: Ends): Result.Result<Lut, ColorError> =>
        Result.gen(function* () {
            const lines = text.split(/\r?\n/v).map((line) => line.trim());
            const [headers, rows] = Array.partition(
                yield* Result.all(
                    lines.flatMap((line, index) => {
                        const [key = '', ...words] = line.split(/\s+/v);
                        const count = HEADERS[key.toUpperCase()];
                        const values = (count === undefined ? [key, ...words] : words).map(Number);
                        const isValid = key.toUpperCase() === 'TITLE' || (values.length === (count ?? 3) && values.every(Number.isFinite));
                        return line === '' || line.startsWith('#') ? [] : [isValid ? Result.succeed({ key: key.toUpperCase(), line, values }) : Result.fail(ColorError.of({ _tag: 'Codec' }, `line ${index + 1}, ${line}`))];
                    }),
                ),
                (entry) => (/^[A-Z]/v.test(entry.key) ? Result.succeed([entry.key, entry] as const) : Result.fail(entry.values)),
            );
            const headerByKey = Record.fromEntries(headers);
            const [curveSize = 0] = headerByKey['LUT_1D_SIZE']?.values ?? [];
            const [cubeSize = 0] = headerByKey['LUT_3D_SIZE']?.values ?? [];
            yield* Result.liftPredicate(
                rows.length,
                (count) => Math.max(curveSize, cubeSize) > 1 && count === curveSize + cubeSize ** 3,
                (count) => ColorError.of({ _tag: 'Codec' }, `line ${lines.length}, ${count} of ${curveSize + cubeSize ** 3} rows`),
            );
            const [low = 0, high = 1] = headerByKey['LUT_3D_INPUT_RANGE']?.values ?? [];
            const [from = low, into = high] = headerByKey['LUT_1D_INPUT_RANGE']?.values ?? [];
            const isShaped = curveSize > 0 && cubeSize > 0;
            const unit = Array.makeBy(3, () => [0, 1] as const);
            const domain = Array.makeBy(3, (axis) => [headerByKey['DOMAIN_MIN']?.values[axis] ?? from, headerByKey['DOMAIN_MAX']?.values[axis] ?? into] as const);
            const lattice: LutTable = {
                from: { name: input.id, range: domain },
                to: { name: output.id, range: unit },
                dims: cubeSize > 0 ? 3 : 1,
                size: cubeSize > 0 ? cubeSize : curveSize,
                domain,
                range: unit,
                data: Float64Array.from(rows.slice(isShaped ? curveSize : 0).flat()),
                ...(isShaped && { shaper: Float64Array.from(rows.slice(0, curveSize).flat(), (value) => (value - low) / (high - low)), shaperSize: curveSize }),
            };
            const title = /"(?<title>.*)"/v.exec(headerByKey['TITLE']?.line ?? '')?.groups?.['title'];
            return Lut.make({ input, output, lattice, ...(title !== undefined && { title }) });
        });

    apply(input: Color): Color;
    apply(input: Raster): Raster;
    apply(input: Color | Raster): Color | Raster {
        const sample = (plain: PlainColorObject): PlainColorObject => {
            const [r = 0, g = 0, b = 0] = apply(
                this.lattice,
                plain.space.to(this.input, plain.coords).map((coord) => coord ?? 0),
            );
            return { space: this.output, coords: [r, g, b], alpha: plain.alpha };
        };
        return isRaster(input) ? input.map(this.output, sample) : Color.fromPlain(sample(input.toPlain()));
    }

    toCube({ title = this.title ?? `${this.input.id} to ${this.output.id}` }: { readonly title?: string | undefined } = {}): string {
        const { dims, size, domain, data, shaper, shaperSize = 0 } = this.lattice;
        const [[low, high] = [0, 1]] = domain;
        const rows = (values: Float64Array) =>
            Array.makeBy(values.length / 3, (row) =>
                Array.fromIterable(values.subarray(3 * row, 3 * row + 3))
                    .map(digits)
                    .join(' '),
            );
        const accuracy = Array.fromNullishOr(this.deviation).map(({ median, max }) => `# Strays from its transform by ${median.toExponential(1)} of the range in the median, ${max.toExponential(1)} at most`);
        const header =
            shaper === undefined
                ? [`TITLE "${title.replaceAll('"', "'").replaceAll(/\s+/gv, ' ')}"`, `LUT_${dims}D_SIZE ${size}`, `DOMAIN_MIN ${domain.map(([least]) => digits(least)).join(' ')}`, `DOMAIN_MAX ${domain.map(([, most]) => digits(most)).join(' ')}`]
                : [`# ${title.replaceAll(/\s+/gv, ' ')}`, `LUT_1D_SIZE ${shaperSize}`, `LUT_1D_INPUT_RANGE ${digits(low)} ${digits(high)}`, `LUT_3D_SIZE ${size}`, `LUT_3D_INPUT_RANGE ${digits(0)} ${digits(1)}`, ...rows(shaper)];
        return [...accuracy, ...header, ...rows(data), ''].join('\n');
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const digits = (value: number) => value.toFixed(8);

const rangeOf = (space: ColorSpace) => Record.values(space.coords).map(({ range = [-Infinity, Infinity] }) => range);

const isRaster = Schema.is(Raster);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Lut };
