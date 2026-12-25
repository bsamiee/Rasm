import { transform } from '@texel/color';
import { type ColorSpace, RGBColorSpace, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { adapt } from 'colorjs.io/src/CATs.js';
import { bisector } from 'd3-array';
import { Array, Effect, Function, Number, Schema, flow } from 'effect';
import { Color } from '#/color';
import { Gradient } from '#/gradient';

// --- [VALUES] --------------------------------------------------------------------------

const MEDIA_WHITE = 203;

const LUMA = [0.2126, 0.7152, 0.0722] as const;

const ACES = {
    into: [
        [0.59719, 0.35458, 0.04823],
        [0.076, 0.90834, 0.01566],
        [0.0284, 0.13383, 0.83777],
    ],
    from: [
        [1.60475, -0.53108, -0.07367],
        [-0.10208, 1.10813, -0.00605],
        [-0.00327, -0.07276, 1.07602],
    ],
};

// --- [TYPES] ---------------------------------------------------------------------------

type Triple = readonly [first: number, second: number, third: number];

type CompiledStep = { readonly space: ColorSpace; readonly run: (coords: Triple) => Triple };

const withDefault =
    <S extends Schema.Top & Schema.WithoutConstructorDefault>(value: NoInfer<S['Type']>) =>
    (schema: S) => {
        const defaultValue = Effect.succeed(value);
        return schema.pipe(Schema.withDecodingDefaultTypeKey<S>(defaultValue), Schema.withConstructorDefault<Schema.withDecodingDefaultTypeKey<S>>(defaultValue));
    };

const Share = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const perChannel = <S extends Schema.Top>(channel: S) => Schema.Tuple([channel, channel, channel]);

const Channels = perChannel(Schema.Finite);

const Knot = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const ascending = Schema.makeFilter((knots: readonly (typeof Knot.Type)[]) => Array.window(knots, 2).every(([left, right]) => left.x < right.x) || 'knots ascend in x');

const Curve = Schema.Array(Knot).check(Schema.isMinLength(2), ascending);

const HueCurve = Schema.NonEmptyArray(Schema.Struct({ ...Knot.fields, x: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 360, exclusiveMaximum: true })) })).check(ascending);

const Rgb = Color.fields.space.check(Schema.makeFilter((space) => space instanceof RGBColorSpace, { expected: 'RGB color space' }));

const Rectangular = Color.fields.space.check(Schema.makeFilter((space) => !space.isPolar, { expected: 'color space without a hue' }));

const amount = Share.pipe(withDefault(1));

const preservesHue = Share.pipe(withDefault(0));

const ToneCurve = Schema.TaggedUnion({
    Neutral: { compression: Share.pipe(withDefault(0.76)), desaturation: Schema.Finite.pipe(withDefault(0.15)) },
    Aces: {},
    Reinhard: { white: Schema.optionalKey(Positive) },
    Filmic: { white: Positive.pipe(withDefault(11.2)), exposure: Schema.Finite.pipe(withDefault(2)), shoulder: Schema.Finite.pipe(withDefault(0.15)), linear: Schema.Finite.pipe(withDefault(0.5)), angle: Schema.Finite.pipe(withDefault(0.1)), toe: Channels.pipe(withDefault([0.2, 0.02, 0.3])) },
    Display: { source: Positive.pipe(withDefault(1000)), peak: Schema.Finite.pipe(withDefault(MEDIA_WHITE)), black: Schema.Finite.pipe(withDefault(0)) },
});

const Step = Schema.TaggedUnion({
    Matrix: {
        amount,
        space: Rectangular.pipe(withDefault(spaces.sRGB_Linear)),
        rows: perChannel(Channels).pipe(
            withDefault([
                [1, 0, 0],
                [0, 1, 0],
                [0, 0, 1],
            ]),
        ),
        offset: Channels.pipe(withDefault([0, 0, 0])),
    },
    WhiteBalance: { amount, neutral: Color, white: Color.pipe(withDefault(Color.white)), method: Schema.optionalKey(Color.AdaptationTransform) },
    Decision: { amount, space: Rgb.pipe(withDefault(spaces.sRGB)), slope: Channels.pipe(withDefault([1, 1, 1])), offset: Channels.pipe(withDefault([0, 0, 0])), power: perChannel(Positive).pipe(withDefault([1, 1, 1])), saturation: Schema.Finite.pipe(withDefault(1)), clamps: Schema.Boolean.pipe(withDefault(false)) },
    Curves: { amount, space: Rectangular.pipe(withDefault(spaces.sRGB)), master: Schema.optionalKey(Curve), channels: perChannel(Schema.NullOr(Curve)).pipe(withDefault([null, null, null])), preservesHue },
    HueCurves: { amount, hue: Schema.optionalKey(HueCurve), chroma: Schema.optionalKey(HueCurve), lightness: Schema.optionalKey(HueCurve) },
    GamutCompression: {
        amount,
        space: Rgb.pipe(withDefault(spaces.ACEScg)),
        limit: perChannel(Schema.Finite.check(Schema.isGreaterThan(1))).pipe(withDefault([1.147, 1.264, 1.312])),
        threshold: perChannel(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1, exclusiveMaximum: true }))).pipe(withDefault([0.815, 0.803, 0.88])),
        power: Positive.pipe(withDefault(1.2)),
    },
    ToneMap: { amount, space: Rgb.pipe(withDefault(spaces.sRGB_Linear)), curve: ToneCurve, preservesHue },
    GradientMap: { amount, colors: Schema.NonEmptyArray(Color), interpolation: Color.Interpolation.pipe(withDefault({})) },
});

class Grade extends Schema.Class<Grade, { readonly brand: unique symbol }>('Grade')({ name: Schema.optionalKey(Schema.NonEmptyString), steps: Schema.Array(Step) }) {
    static readonly Step = Step;

    static readonly ToneCurve = ToneCurve;

    transform(): (color: Color) => Color {
        const steps = this.steps.map((step) => ({ ratio: step.amount, ...compileStep(step) }));
        return (color) => {
            const { space, coords } = steps.reduce<Pick<Color, 'space' | 'coords'>>((state, { space: into, ratio, run }) => {
                const [first, second, third] = state.space.to(into, [...state.coords]);
                const from: Triple = [first ?? 0, second ?? 0, third ?? 0];
                return { space: into, coords: mixTriples(from, run(from), ratio) };
            }, color);
            return Color.fromPlain({ space: color.space, coords: space.to(color.space, [...coords]), alpha: color.alpha });
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ARITHMETIC]

const zipTriples = ([a, b, c]: Triple, [x, y, z]: Triple, join: (left: number, right: number) => number): Triple => [join(a, x), join(b, y), join(c, z)];

const mapTriple = ([first, second, third]: Triple, change: (value: number) => number): Triple => [change(first), change(second), change(third)];

const mixTriples = (from: Triple, to: Triple, ratio: number): Triple => (ratio === 1 ? to : zipTriples(from, to, (low, high) => low + (high - low) * ratio));

const largest = ([first, second, third]: Triple) => Math.max(first, second, third);

const makeMatrixTransform = (rows: readonly (readonly number[])[]): CompiledStep['run'] => {
    const matrix = rows.map((row) => [...row]);
    return (coords) => {
        const [first = 0, second = 0, third = 0] = transform([...coords], matrix);
        return [first, second, third];
    };
};

const keepProportions = (from: Triple, to: Triple, hueWeight: number): Triple => {
    const peak = largest(from);
    const scale = largest(to) / peak;
    return hueWeight === 0 || peak <= 0
        ? to
        : mixTriples(
              to,
              mapTriple(from, (value) => value * scale),
              hueWeight,
          );
};

// --- [CURVES]

const PIECES = bisector(({ x, width }: { readonly x: number; readonly width: number }) => x + width);

const interpolateKnots = (knots: readonly (typeof Knot.Type)[]): ((value: number) => number) => {
    const secants = Array.window(knots, 2).map(([left, right]) => ({ ...left, width: right.x - left.x, secant: (right.y - left.y) / (right.x - left.x) }));
    const bends = Array.window(secants, 2).map(([before, after]) => {
        const parabola = (before.secant * after.width + after.secant * before.width) / (before.width + after.width);
        return (Number.sign(before.secant) + Number.sign(after.secant)) * Math.min(Math.abs(before.secant), Math.abs(after.secant), Math.abs(parabola) / 2);
    });
    const outerSlope = (secant = 0, bend = secant) => (3 * secant - bend) / 2;
    const slopes = [outerSlope(secants[0]?.secant, bends[0]), ...bends, outerSlope(secants.at(-1)?.secant, bends.at(-1))];
    const pieces = secants.map((piece, index) => ({ ...piece, start: slopes[index] ?? 0, end: slopes[index + 1] ?? 0 }));
    return (value) => {
        const { x, y, width, secant, start, end } = Array.getUnsafe(pieces, Number.min(PIECES.left(pieces, value), pieces.length - 1));
        const fraction = (value - x) / width;
        const t = Color.clampUnit(fraction);
        return y + width * (t * (start + t * (3 * secant - 2 * start - end + t * (start + end - 2 * secant))) + (fraction - t) * (fraction < 0 ? start : end));
    };
};

const interpolateByHue = (knots: readonly (typeof Knot.Type)[] | undefined, fallback: number) => (knots === undefined ? Function.constant(fallback) : interpolateKnots([-360, 0, 360].flatMap((turn) => knots.map(({ x, y }) => ({ x: x + turn, y })))));

// --- [TONES]

const neutral =
    ({ compression, desaturation }: (typeof ToneCurve.cases.Neutral)['Type']) =>
    (light: Triple): Triple => {
        const minimum = Math.min(light[0], light[1], light[2]);
        const offset = minimum < 0.08 ? minimum - 6.25 * minimum ** 2 : 0.04;
        const lowered = mapTriple(light, (value) => value - offset);
        const peak = largest(lowered);
        const pressed = 1 - (1 - compression) ** 2 / (peak + 1 - 2 * compression);
        return peak <= compression
            ? lowered
            : mixTriples(
                  mapTriple(lowered, (value) => (value * pressed) / peak),
                  [pressed, pressed, pressed],
                  1 - 1 / (desaturation * (peak - pressed) + 1),
              );
    };

const aces = (): CompiledStep['run'] => {
    const into = makeMatrixTransform(ACES.into);
    const from = makeMatrixTransform(ACES.from);
    return (light) => {
        const toned = mapTriple(into(light), (value) => (value * (value + 0.0245786) - 0.000090537) / (value * (0.983729 * value + 0.432951) + 0.238081));
        return mapTriple(from(toned), Color.clampUnit);
    };
};

const reinhard =
    ({ white }: (typeof ToneCurve.cases.Reinhard)['Type']) =>
    (light: number) =>
        (light * (white === undefined ? 1 : 1 + light / white ** 2)) / (1 + light);

const filmic = ({ white, exposure, shoulder, linear, angle, toe: [strength, numerator, denominator] }: (typeof ToneCurve.cases.Filmic)['Type']) => {
    const film = (light: number) => (light * (shoulder * light + angle * linear) + strength * numerator) / (light * (shoulder * light + linear) + strength * denominator) - numerator / denominator;
    return (light: number) => film(exposure * light) / film(white);
};

const createDisplayCurve = ({ source, peak, black }: (typeof ToneCurve.cases.Display)['Type']) => {
    const encodeLight = (light: number) => spaces.REC_2100_PQ.fromBase([light, light, light])[0];
    const low = encodeLight(0);
    const range = encodeLight(source / MEDIA_WHITE) - low;
    const maximum = (encodeLight(Math.min(peak, source) / MEDIA_WHITE) - low) / range;
    const minimum = (encodeLight(black / MEDIA_WHITE) - low) / range;
    const knee = 1.5 * maximum - 0.5;
    return (light: number) => {
        const code = Color.clampUnit((encodeLight(light) - low) / range);
        const t = (code - knee) / (1 - knee);
        const rollOffCode = code < knee || knee === 1 ? code : (2 * t ** 3 - 3 * t ** 2 + 1) * knee + (t ** 3 - 2 * t ** 2 + t) * (1 - knee) + (3 * t ** 2 - 2 * t ** 3) * maximum;
        const encoded = (rollOffCode + minimum * (1 - rollOffCode) ** 4) * range + low;
        return spaces.REC_2100_PQ.toBase([encoded, encoded, encoded])[0];
    };
};

const applyPerChannel =
    (change: (light: number) => number): CompiledStep['run'] =>
    (light) =>
        mapTriple(light, change);

const makeToneCurve = ToneCurve.match({ Neutral: neutral, Aces: aces, Reinhard: flow(reinhard, applyPerChannel), Filmic: flow(filmic, applyPerChannel), Display: flow(createDisplayCurve, applyPerChannel) });

// --- [STEPS]

const chromaticity = (color: Color): [x: number, y: number, z: number] => {
    const [x, y, z] = color.components(spaces.XYZ_D65);
    return y > 0 ? [x / y, 1, z / y] : Color.white.components(spaces.XYZ_D65);
};

const compileStep = Step.match({
    Matrix: ({ space, rows, offset }): CompiledStep => {
        const turn = makeMatrixTransform(rows);
        return { space, run: (coords) => zipTriples(turn(coords), offset, Number.sum) };
    },
    WhiteBalance: ({ neutral: neutralColor, white, method }): CompiledStep => ({ space: spaces.XYZ_D65, run: makeMatrixTransform(adapt(chromaticity(neutralColor), chromaticity(white), method)) }),
    Decision: ({ space, slope, offset, power, saturation, clamps }): CompiledStep => {
        const bound = clamps ? Color.clampUnit : Function.identity<number>;
        return {
            space,
            run: (rgb) => {
                const moved = mapTriple(zipTriples(zipTriples(rgb, slope, Number.multiply), offset, Number.sum), bound);
                const raised = zipTriples(moved, power, (value, exponent) => (value < 0 ? value : value ** exponent));
                const luma = Number.sumAll(zipTriples(LUMA, raised, Number.multiply));
                return mapTriple(raised, (value) => bound(luma + saturation * (value - luma)));
            },
        };
    },
    Curves: ({ space, master, channels, preservesHue: hueWeight }): CompiledStep => {
        const [first, second, third] = channels.map((knots) => (knots === null ? Function.identity<number> : interpolateKnots(knots)));
        const masterCurve = master === undefined ? Function.identity<number> : interpolateKnots(master);
        return {
            space,
            run: (coords) => {
                const channelValues: Triple = [first?.(coords[0]) ?? 0, second?.(coords[1]) ?? 0, third?.(coords[2]) ?? 0];
                return keepProportions(channelValues, mapTriple(channelValues, masterCurve), hueWeight);
            },
        };
    },
    HueCurves: ({ hue, chroma, lightness }): CompiledStep => {
        const shift = interpolateByHue(hue, 0);
        const gain = interpolateByHue(chroma, 1);
        const lift = interpolateByHue(lightness, 0);
        return {
            space: spaces.OKLab,
            run: ([level, a, b]) => {
                const colorfulness = Math.hypot(a, b);
                const angle = constrain((Math.atan2(b, a) * 180) / Math.PI);
                const targetHue = ((angle + shift(angle)) * Math.PI) / 180;
                const scaledColorfulness = colorfulness * Number.max(gain(angle), 0);
                return [level + lift(angle) * colorfulness, scaledColorfulness * Math.cos(targetHue), scaledColorfulness * Math.sin(targetHue)];
            },
        };
    },
    GamutCompression: ({ space, limit, threshold, power }): CompiledStep => {
        const scale = zipTriples(limit, threshold, (maximum, start) => (maximum - start) / (((1 - start) / (maximum - start)) ** -power - 1) ** (1 / power));
        return {
            space,
            run: (rgb) => {
                const peak = largest(rgb);
                const size = Math.abs(peak);
                const distance = mapTriple(rgb, (value) => (peak - value) / size);
                const overshoot = zipTriples(zipTriples(distance, threshold, Number.subtract), scale, (excess, reach) => excess / reach);
                const bent = mapTriple(overshoot, (excess) => excess / (1 + Number.max(excess, 0) ** power) ** (1 / power));
                return size === 0 ? rgb : zipTriples(zipTriples(bent, scale, Number.multiply), threshold, (excess, start) => peak - (start + excess) * size);
            },
        };
    },
    ToneMap: ({ space, curve, preservesHue: hueWeight }): CompiledStep => {
        const run = makeToneCurve(curve);
        return {
            space,
            run: (rgb) => {
                const light = mapTriple(rgb, (value) => Number.max(value, 0));
                return keepProportions(light, run(light), hueWeight);
            },
        };
    },
    GradientMap: ({ colors, interpolation }): CompiledStep => {
        const { at } = Gradient.linear(colors, interpolation);
        return { space: spaces.OKLab, run: ([lightness]) => at(lightness).components(spaces.OKLab) };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Grade };
