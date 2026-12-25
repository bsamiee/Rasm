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

type Compiled = { readonly space: ColorSpace; readonly run: (coords: Triple) => Triple };

const initial =
    <S extends Schema.Top & Schema.WithoutConstructorDefault>(value: NoInfer<S['Type']>) =>
    (schema: S) => {
        const held = Effect.succeed(value);
        return schema.pipe(Schema.withDecodingDefaultTypeKey<S>(held), Schema.withConstructorDefault<Schema.withDecodingDefaultTypeKey<S>>(held));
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

const amount = Share.pipe(initial(1));

const preservesHue = Share.pipe(initial(0));

const ToneCurve = Schema.TaggedUnion({
    Neutral: { compression: Share.pipe(initial(0.76)), desaturation: Schema.Finite.pipe(initial(0.15)) },
    Aces: {},
    Reinhard: { white: Schema.optionalKey(Positive) },
    Filmic: { white: Positive.pipe(initial(11.2)), exposure: Schema.Finite.pipe(initial(2)), shoulder: Schema.Finite.pipe(initial(0.15)), linear: Schema.Finite.pipe(initial(0.5)), angle: Schema.Finite.pipe(initial(0.1)), toe: Channels.pipe(initial([0.2, 0.02, 0.3])) },
    Display: { source: Positive.pipe(initial(1000)), peak: Schema.Finite.pipe(initial(MEDIA_WHITE)), black: Schema.Finite.pipe(initial(0)) },
});

const Step = Schema.TaggedUnion({
    Matrix: {
        amount,
        space: Rectangular.pipe(initial(spaces.sRGB_Linear)),
        rows: perChannel(Channels).pipe(
            initial([
                [1, 0, 0],
                [0, 1, 0],
                [0, 0, 1],
            ]),
        ),
        offset: Channels.pipe(initial([0, 0, 0])),
    },
    WhiteBalance: { amount, neutral: Color, white: Color.pipe(initial(Color.white)), method: Schema.optionalKey(Color.Adaptation) },
    Decision: { amount, space: Rgb.pipe(initial(spaces.sRGB)), slope: Channels.pipe(initial([1, 1, 1])), offset: Channels.pipe(initial([0, 0, 0])), power: perChannel(Positive).pipe(initial([1, 1, 1])), saturation: Schema.Finite.pipe(initial(1)), clamps: Schema.Boolean.pipe(initial(false)) },
    Curves: { amount, space: Rectangular.pipe(initial(spaces.sRGB)), master: Schema.optionalKey(Curve), channels: perChannel(Schema.NullOr(Curve)).pipe(initial([null, null, null])), preservesHue },
    HueCurves: { amount, hue: Schema.optionalKey(HueCurve), chroma: Schema.optionalKey(HueCurve), lightness: Schema.optionalKey(HueCurve) },
    GamutCompression: {
        amount,
        space: Rgb.pipe(initial(spaces.ACEScg)),
        limit: perChannel(Schema.Finite.check(Schema.isGreaterThan(1))).pipe(initial([1.147, 1.264, 1.312])),
        threshold: perChannel(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1, exclusiveMaximum: true }))).pipe(initial([0.815, 0.803, 0.88])),
        power: Positive.pipe(initial(1.2)),
    },
    ToneMap: { amount, space: Rgb.pipe(initial(spaces.sRGB_Linear)), curve: ToneCurve, preservesHue },
    GradientMap: { amount, colors: Schema.NonEmptyArray(Color), interpolation: Color.Interpolation.pipe(initial({})) },
});

class Grade extends Schema.Class<Grade, { readonly brand: unique symbol }>('Grade')({ name: Schema.optionalKey(Schema.NonEmptyString), steps: Schema.Array(Step) }) {
    static readonly Step = Step;

    static readonly ToneCurve = ToneCurve;

    transform(): (color: Color) => Color {
        const steps = this.steps.map((step) => ({ ratio: step.amount, ...compiled(step) }));
        return (color) => {
            const { space, coords } = steps.reduce<Pick<Color, 'space' | 'coords'>>((held, { space: into, ratio, run }) => {
                const [first, second, third] = held.space.to(into, [...held.coords]);
                const from: Triple = [first ?? 0, second ?? 0, third ?? 0];
                return { space: into, coords: mixed(from, run(from), ratio) };
            }, color);
            return Color.fromPlain({ space: color.space, coords: space.to(color.space, [...coords]), alpha: color.alpha });
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ARITHMETIC]

const zipped = ([a, b, c]: Triple, [x, y, z]: Triple, join: (left: number, right: number) => number): Triple => [join(a, x), join(b, y), join(c, z)];

const each = ([first, second, third]: Triple, change: (value: number) => number): Triple => [change(first), change(second), change(third)];

const mixed = (from: Triple, to: Triple, ratio: number): Triple => (ratio === 1 ? to : zipped(from, to, (low, high) => low + (high - low) * ratio));

const largest = ([first, second, third]: Triple) => Math.max(first, second, third);

const turned = (rows: readonly (readonly number[])[]): Compiled['run'] => {
    const matrix = rows.map((row) => [...row]);
    return (coords) => {
        const [first = 0, second = 0, third = 0] = transform([...coords], matrix);
        return [first, second, third];
    };
};

const proportional = (from: Triple, to: Triple, keeps: number): Triple => {
    const peak = largest(from);
    const scale = largest(to) / peak;
    return keeps === 0 || peak <= 0
        ? to
        : mixed(
              to,
              each(from, (value) => value * scale),
              keeps,
          );
};

// --- [CURVES]

const PIECES = bisector(({ x, width }: { readonly x: number; readonly width: number }) => x + width);

const interpolated = (knots: readonly (typeof Knot.Type)[]): ((value: number) => number) => {
    const secants = Array.window(knots, 2).map(([left, right]) => ({ ...left, width: right.x - left.x, secant: (right.y - left.y) / (right.x - left.x) }));
    const bends = Array.window(secants, 2).map(([before, after]) => {
        const parabola = (before.secant * after.width + after.secant * before.width) / (before.width + after.width);
        return (Number.sign(before.secant) + Number.sign(after.secant)) * Math.min(Math.abs(before.secant), Math.abs(after.secant), Math.abs(parabola) / 2);
    });
    const outer = (secant = 0, bend = secant) => (3 * secant - bend) / 2;
    const slopes = [outer(secants[0]?.secant, bends[0]), ...bends, outer(secants.at(-1)?.secant, bends.at(-1))];
    const pieces = secants.map((piece, index) => ({ ...piece, start: slopes[index] ?? 0, end: slopes[index + 1] ?? 0 }));
    return (value) => {
        const { x, y, width, secant, start, end } = Array.getUnsafe(pieces, Number.min(PIECES.left(pieces, value), pieces.length - 1));
        const along = (value - x) / width;
        const t = Color.clampUnit(along);
        return y + width * (t * (start + t * (3 * secant - 2 * start - end + t * (start + end - 2 * secant))) + (along - t) * (along < 0 ? start : end));
    };
};

const byHue = (knots: readonly (typeof Knot.Type)[] | undefined, still: number) => (knots === undefined ? Function.constant(still) : interpolated([-360, 0, 360].flatMap((turn) => knots.map(({ x, y }) => ({ x: x + turn, y })))));

// --- [TONES]

const neutral =
    ({ compression, desaturation }: (typeof ToneCurve.cases.Neutral)['Type']) =>
    (light: Triple): Triple => {
        const least = Math.min(light[0], light[1], light[2]);
        const offset = least < 0.08 ? least - 6.25 * least ** 2 : 0.04;
        const lowered = each(light, (value) => value - offset);
        const peak = largest(lowered);
        const pressed = 1 - (1 - compression) ** 2 / (peak + 1 - 2 * compression);
        return peak <= compression
            ? lowered
            : mixed(
                  each(lowered, (value) => (value * pressed) / peak),
                  [pressed, pressed, pressed],
                  1 - 1 / (desaturation * (peak - pressed) + 1),
              );
    };

const aces = (): Compiled['run'] => {
    const into = turned(ACES.into);
    const from = turned(ACES.from);
    return (light) => {
        const toned = each(into(light), (value) => (value * (value + 0.0245786) - 0.000090537) / (value * (0.983729 * value + 0.432951) + 0.238081));
        return each(from(toned), Color.clampUnit);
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

const displayed = ({ source, peak, black }: (typeof ToneCurve.cases.Display)['Type']) => {
    const coded = (light: number) => spaces.REC_2100_PQ.fromBase([light, light, light])[0];
    const low = coded(0);
    const range = coded(source / MEDIA_WHITE) - low;
    const most = (coded(Math.min(peak, source) / MEDIA_WHITE) - low) / range;
    const least = (coded(black / MEDIA_WHITE) - low) / range;
    const knee = 1.5 * most - 0.5;
    return (light: number) => {
        const code = Color.clampUnit((coded(light) - low) / range);
        const t = (code - knee) / (1 - knee);
        const rolled = code < knee || knee === 1 ? code : (2 * t ** 3 - 3 * t ** 2 + 1) * knee + (t ** 3 - 2 * t ** 2 + t) * (1 - knee) + (3 * t ** 2 - 2 * t ** 3) * most;
        const encoded = (rolled + least * (1 - rolled) ** 4) * range + low;
        return spaces.REC_2100_PQ.toBase([encoded, encoded, encoded])[0];
    };
};

const channelwise =
    (change: (light: number) => number): Compiled['run'] =>
    (light) =>
        each(light, change);

const toneMapped = ToneCurve.match({ Neutral: neutral, Aces: aces, Reinhard: flow(reinhard, channelwise), Filmic: flow(filmic, channelwise), Display: flow(displayed, channelwise) });

// --- [STEPS]

const chromaticity = (color: Color): [x: number, y: number, z: number] => {
    const [x, y, z] = color.components(spaces.XYZ_D65);
    return y > 0 ? [x / y, 1, z / y] : Color.white.components(spaces.XYZ_D65);
};

const compiled = Step.match({
    Matrix: ({ space, rows, offset }): Compiled => {
        const turn = turned(rows);
        return { space, run: (coords) => zipped(turn(coords), offset, Number.sum) };
    },
    WhiteBalance: ({ neutral: picked, white, method }): Compiled => ({ space: spaces.XYZ_D65, run: turned(adapt(chromaticity(picked), chromaticity(white), method)) }),
    Decision: ({ space, slope, offset, power, saturation, clamps }): Compiled => {
        const bound = clamps ? Color.clampUnit : Function.identity<number>;
        return {
            space,
            run: (rgb) => {
                const moved = each(zipped(zipped(rgb, slope, Number.multiply), offset, Number.sum), bound);
                const raised = zipped(moved, power, (value, exponent) => (value < 0 ? value : value ** exponent));
                const luma = Number.sumAll(zipped(LUMA, raised, Number.multiply));
                return each(raised, (value) => bound(luma + saturation * (value - luma)));
            },
        };
    },
    Curves: ({ space, master, channels, preservesHue: keeps }): Compiled => {
        const [first, second, third] = channels.map((knots) => (knots === null ? Function.identity<number> : interpolated(knots)));
        const all = master === undefined ? Function.identity<number> : interpolated(master);
        return {
            space,
            run: (coords) => {
                const own: Triple = [first?.(coords[0]) ?? 0, second?.(coords[1]) ?? 0, third?.(coords[2]) ?? 0];
                return proportional(own, each(own, all), keeps);
            },
        };
    },
    HueCurves: ({ hue, chroma, lightness }): Compiled => {
        const shift = byHue(hue, 0);
        const gain = byHue(chroma, 1);
        const lift = byHue(lightness, 0);
        return {
            space: spaces.OKLab,
            run: ([level, a, b]) => {
                const colorfulness = Math.hypot(a, b);
                const angle = constrain((Math.atan2(b, a) * 180) / Math.PI);
                const into = ((angle + shift(angle)) * Math.PI) / 180;
                const reached = colorfulness * Number.max(gain(angle), 0);
                return [level + lift(angle) * colorfulness, reached * Math.cos(into), reached * Math.sin(into)];
            },
        };
    },
    GamutCompression: ({ space, limit, threshold, power }): Compiled => {
        const scale = zipped(limit, threshold, (most, start) => (most - start) / (((1 - start) / (most - start)) ** -power - 1) ** (1 / power));
        return {
            space,
            run: (rgb) => {
                const peak = largest(rgb);
                const size = Math.abs(peak);
                const distance = each(rgb, (value) => (peak - value) / size);
                const past = zipped(zipped(distance, threshold, Number.subtract), scale, (excess, reach) => excess / reach);
                const bent = each(past, (excess) => excess / (1 + Number.max(excess, 0) ** power) ** (1 / power));
                return size === 0 ? rgb : zipped(zipped(bent, scale, Number.multiply), threshold, (excess, start) => peak - (start + excess) * size);
            },
        };
    },
    ToneMap: ({ space, curve, preservesHue: keeps }): Compiled => {
        const run = toneMapped(curve);
        return {
            space,
            run: (rgb) => {
                const light = each(rgb, (value) => Number.max(value, 0));
                return proportional(light, run(light), keeps);
            },
        };
    },
    GradientMap: ({ colors, interpolation }): Compiled => {
        const { at } = Gradient.linear(colors, interpolation);
        return { space: spaces.OKLab, run: ([lightness]) => at(lightness).components(spaces.OKLab) };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Grade };
