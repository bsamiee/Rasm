import { spaces } from 'colorjs.io/fn';
import { interpolate } from 'colorjs.io/src/util.js';
import { Array, Function, Match, Number, Option, Record, Result, Schema } from 'effect';
import { fcnnlsVector } from 'ml-fcnnls';
import { levenbergMarquardt } from 'ml-levenberg-marquardt';
import spectral from 'spectral.js';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { Spectrum } from '#/spectral/spectrum';

// --- [TYPES] ---------------------------------------------------------------------------

class Pigment extends Schema.Class<Pigment, { readonly brand: unique symbol }>('Pigment')(
    Schema.Struct({ absorption: Spectrum, scattering: Spectrum }).check(
        Schema.makeFilter(({ absorption, scattering }) => absorption.start === scattering.start && absorption.step === scattering.step && absorption.values.length === scattering.values.length && absorption.values.every((value) => value >= 0) && scattering.values.every((value) => value > 0), {
            expected: 'non-negative absorption and positive scattering on one grid',
        }),
    ),
) {
    static readonly Mixture = Schema.NonEmptyArray(Schema.Tuple([Pigment, Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))]))
        .check(Schema.makeFilter((stops) => Number.sumAll(stops.map(([, concentration]) => concentration)) > 0 || 'concentrations total above zero'))
        .pipe(Schema.brand('Mixture'));

    static readonly fromReflectance = (reflectance: Spectrum): Pigment => Pigment.#scattered(reflectance, 1);

    static readonly fromColor = (color: Color, { tintingStrength }: { readonly tintingStrength?: number | undefined } = {}): Pigment => {
        const reflectance = Spectrum.fromColor(color);
        const paint = new spectral.Color(reflectance.values);
        return Pigment.#scattered(reflectance, (tintingStrength ?? paint.tintingStrength) ** 2 * paint.luminance);
    };

    static readonly calibrate = (masstone: Spectrum, { reflectance, concentration }: { readonly reflectance: Spectrum; readonly concentration: number }, white: Pigment): Result.Result<Pigment, ColorError> => {
        const { tinted, absorption, scattering } = Record.map({ tinted: reflectance, absorption: white.absorption, scattering: white.scattering }, (spectrum) => spectrum.resample(grid(masstone)).values);
        const scatter = Array.map(masstone.values, (value, band) => {
            const tint = ratio(Array.getUnsafe(tinted, band));
            return ((1 - concentration) * (Array.getUnsafe(absorption, band) - tint * Array.getUnsafe(scattering, band))) / (concentration * (tint - ratio(value)));
        });
        return Result.mapError(Schema.decodeResult(Pigment)({ absorption: { ...masstone, values: Array.zipWith(masstone.values, scatter, (value, side) => ratio(value) * side) }, scattering: { ...masstone, values: scatter } }), ColorError.from({ _tag: 'Domain' }, 'pigment'));
    };

    static readonly #scattered = (reflectance: Spectrum, scattering: number): Pigment =>
        Pigment.make({ absorption: Spectrum.make({ ...reflectance, values: Array.map(reflectance.values, (value) => ratio(value) * scattering) }), scattering: Spectrum.make({ ...reflectance, values: Array.map(reflectance.values, Function.constant(scattering)) }) });

    // --- [MIXING]

    static readonly mix = (mixture: typeof Pigment.Mixture.Type): Pigment => {
        const [head] = Array.headNonEmpty(mixture);
        const wavelengths = grid(head.absorption);
        return Pigment.make(
            Record.map(Pigment.fields, (_schema, side) => {
                const bands = Array.map(mixture, ([pigment, concentration]) => Array.map(pigment[side].resample(wavelengths).values, (value) => concentration * value));
                return Spectrum.make({ ...head[side], values: Array.map(Array.headNonEmpty(bands), (_value, band) => Number.sumAll(bands.map((row) => Array.getUnsafe(row, band)))) });
            }),
        );
    };

    static readonly between = (from: Color, into: Color, viewing?: Parameters<Spectrum['color']>[0]): ((share: number) => Color) => {
        const start = Pigment.fromColor(from);
        const end = Pigment.fromColor(into);
        return (share) =>
            Pigment.mix(
                Pigment.Mixture.make([
                    [start, (1 - share) ** 2],
                    [end, share ** 2],
                ]),
            )
                .color(viewing)
                .withAlpha(interpolate(from.alpha, into.alpha, share));
    };

    static readonly recipe = (target: Color | Spectrum, palette: Array.NonEmptyReadonlyArray<Pigment>, viewing?: Parameters<Spectrum['color']>[0]): Result.Result<{ readonly concentrations: Array.NonEmptyReadonlyArray<number>; readonly color: Color; readonly distance: number }, ColorError> =>
        Result.gen(function* () {
            const wavelengths = grid(Array.headNonEmpty(palette).absorption);
            const bands = Array.map(palette, (pigment) => Record.map(Pigment.fields, (_schema, side) => pigment[side].resample(wavelengths).values));
            const { measured, objective } = Match.value(target).pipe(
                Match.when(isSpectrum, (spectrum) => ({ measured: spectrum, objective: spectrum.color(viewing) })),
                Match.orElse((color) => ({ measured: Spectrum.fromColor(color), objective: color })),
            );
            const ratios = Array.map(measured.resample(wavelengths).values, ratio);
            const mixtureOf = (concentrations: readonly number[]) => Pigment.Mixture.makeOption(Array.map(palette, (pigment, index) => [pigment, Array.getUnsafe(concentrations, index)] as const));
            const shares = (concentrations: readonly number[]) => {
                const total = Number.sumAll(concentrations);
                return Array.map(palette, (_pigment, index) => Array.getUnsafe(concentrations, index) / total);
            };
            const seed = fcnnlsVector([...Array.map(ratios, (quotient, band) => bands.map(({ absorption, scattering }) => Array.getUnsafe(absorption, band) - quotient * Array.getUnsafe(scattering, band))), palette.map(Function.constant(1))], [...ratios.map(Function.constant(0)), 1]).K.to1DArray();
            const goal = objective.components(spaces.OKLab);
            const { parameterValues } = levenbergMarquardt(
                { x: goal.map((_coord, axis) => axis), y: goal },
                (concentrations) => {
                    const coords = Option.match(mixtureOf(concentrations), { onNone: () => goal.map(Function.constant(Number.Number.NaN)), onSome: (mixture) => Pigment.mix(mixture).color(viewing).components(spaces.OKLab) });
                    return (axis) => coords[axis] ?? Number.Number.NaN;
                },
                { initialValues: shares(seed), minValues: seed.map(Function.constant(0)) },
            );
            const concentrations = shares(parameterValues);
            const color = Pigment.mix(yield* Result.fromOption(mixtureOf(concentrations), ColorError.from({ _tag: 'Domain' }, 'recipe'))).color(viewing);
            const residual = color.deltaE(objective, 'OK');
            return residual > Color.jnd ? yield* Result.fail(ColorError.of({ _tag: 'Unsolved', measure: 'OK', required: Color.jnd, reached: residual }, 'recipe', undefined, { closest: color })) : { concentrations, color, distance: color.deltaE(objective) };
        });

    // --- [MEASUREMENTS]

    reflectance({ surface }: { readonly surface?: { readonly refractiveIndex: number } | undefined } = {}): Spectrum {
        const body = Array.zipWith(this.absorption.values, this.scattering.values, (absorption, scattering) => {
            const quotient = absorption / scattering;
            return 1 + quotient - Math.sqrt(quotient ** 2 + 2 * quotient);
        });
        return Spectrum.make({
            ...this.absorption,
            values: Option.fromUndefinedOr(surface).pipe(
                Option.filter(({ refractiveIndex }) => refractiveIndex !== 1),
                Option.match({
                    onNone: () => body,
                    onSome: ({ refractiveIndex }) => {
                        const square = refractiveIndex ** 2;
                        const external = ((refractiveIndex - 1) / (refractiveIndex + 1)) ** 2;
                        const diffuse =
                            1 / 2 +
                            ((refractiveIndex - 1) * (3 * refractiveIndex + 1)) / (6 * (refractiveIndex + 1) ** 2) +
                            ((square * (square - 1) ** 2) / (square + 1) ** 3) * Math.log((refractiveIndex - 1) / (refractiveIndex + 1)) -
                            (2 * refractiveIndex ** 3 * (square + 2 * refractiveIndex - 1)) / ((square + 1) * (square ** 2 - 1)) +
                            ((8 * square ** 2 * (square ** 2 + 1)) / ((square + 1) * (square ** 2 - 1) ** 2)) * Math.log(refractiveIndex);
                        const internal = 1 - (1 - diffuse) / square;
                        return Array.map(body, (opaque) => external + ((1 - external) * (1 - internal) * opaque) / (1 - internal * opaque));
                    },
                }),
            ),
        });
    }

    layer(substrate: Spectrum, thickness: number): Spectrum {
        const ground = substrate.resample(grid(this.absorption)).values;
        return Spectrum.make({
            ...this.absorption,
            values: Array.map(this.absorption.values, (absorption, band) => {
                const scattering = Array.getUnsafe(this.scattering.values, band);
                const backing = Array.getUnsafe(ground, band);
                const a = 1 + absorption / scattering;
                const b = Math.sqrt(a ** 2 - 1);
                const depth = Option.getOrElse(Number.divide(Math.tanh(b * scattering * thickness), b), () => scattering * thickness);
                return (depth * (1 - a * backing) + backing) / (depth * (a - backing) + 1);
            }),
        });
    }

    opacity(thickness: number): number {
        const { black, white } = Record.map({ black: 0, white: 1 }, (ground) =>
            this.layer(Spectrum.make({ ...this.absorption, values: Array.map(this.absorption.values, Function.constant(ground)) }), thickness)
                .color()
                .luminance(),
        );
        return black / white;
    }

    color(options?: Parameters<Spectrum['color']>[0]): Color {
        return this.reflectance().color(options);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const grid = ({ start, step, values }: Spectrum) => ({ start, step, count: values.length });

const ratio = (reflectance: number) => {
    const floored = Math.max(Number.Number.EPSILON, reflectance);
    return (1 - floored) ** 2 / (2 * floored);
};

const isSpectrum = Schema.is(Spectrum);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pigment };
