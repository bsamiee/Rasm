import { type ColorSpace, type Methods, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { type Cam16Environment, type Cam16Input, type Cam16Object, M as MATRICES, adapt, environment, fromCam16, hueQuadrature, invHueQuadrature, toCam16, unadapt } from 'colorjs.io/src/spaces/cam16.js';
import { multiplyMatrices, spow } from 'colorjs.io/src/util.js';
import { Array, Function, Match, Number, Option, Record, Schema, Struct, pipe } from 'effect';
import { Color } from '#/color';

// --- [VALUES] --------------------------------------------------------------------------

const { cat16, cat16Inv, m1 } = Schema.decodeUnknownSync(Schema.Struct(Struct.Record(['cat16', 'cat16Inv', 'm1'], Schema.Finite.pipe(Schema.Array, Schema.mutable, Schema.Array, Schema.mutable))))(MATRICES);

const ECCENTRICITY = [
    [-0.0582, -0.1475],
    [-0.0258, -0.0308],
    [-0.1347, 0.0385],
    [0.0289, 0.0096],
] as const;

const MODELS = {
    Cam16: { forward: toCam16, inverse: fromCam16 },
    Hellwig2022: {
        forward: (xyz, env) => {
            const white = achromatic(coneResponse(env.refWhite, env));
            const response = coneResponse(xyz, env);
            const [r, g, b] = response;
            const redGreen = r - (12 * g) / 11 + b / 11;
            const yellowBlue = (r + g - 2 * b) / 9;
            const angle = Math.atan2(yellowBlue, redGreen);
            const J = 100 * spow(achromatic(response) / white, env.c * env.z);
            const M = colorfulnessScale(angle, env) * Math.hypot(redGreen, yellowBlue);
            const Q = (J * white) / (50 * env.c);
            const h = constrain((angle * 180) / Math.PI);
            return { J, C: (35 * M) / white, h, s: Option.getOrElse(Number.divide(100 * M, Q), () => 0), Q, M, H: hueQuadrature(h) };
        },
        inverse: ({ J, Q, C, M, s, h, H }, env) => {
            const white = achromatic(coneResponse(env.refWhite, env));
            const brightness = Q ?? (J * white) / (50 * env.c);
            const angle = ((h ?? invHueQuadrature(H)) * Math.PI) / 180;
            const radius = (M ?? (C === undefined ? (s * brightness) / 100 : (C * white) / 35)) / colorfulnessScale(angle, env);
            const response = multiplyMatrices(m1, [white * spow((brightness * env.c) / (2 * white), 1 / (env.c * env.z)), radius * Math.cos(angle), radius * Math.sin(angle)]).map((channel) => channel / 1403);
            return triple(multiplyMatrices(cat16Inv, Array.zipWith(unadapt(triple(response), env.fl), env.dRgbInv, Number.multiply)).map((channel) => channel / 100));
        },
    },
} as const satisfies Record<string, { forward(xyz: [number, number, number], env: Cam16Environment): Cam16Object; inverse(correlates: Cam16Input, env: Cam16Environment): [number, number, number] }>;

const UNIFORM = { lightness: 0.007, colorfulness: 0.0228 } as const;

const DEFAULT_MODEL = { _tag: 'Cam16' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Share = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Correlates = Schema.Struct(Struct.Record(['J', 'C', 'h', 's', 'Q', 'M', 'H'], Schema.Finite));

class ViewingConditions extends Schema.Class<ViewingConditions, { readonly brand: unique symbol }>('ViewingConditions')({
    white: Color,
    adapting: Schema.Finite.check(Schema.isGreaterThan(0)),
    background: Share,
    surround: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    glare: Share,
    adaptation: Schema.TaggedUnion({ Discounted: {}, Partial: {} }),
}) {
    static readonly Model = Schema.TaggedUnion(Record.map(MODELS, () => ({})));

    static readonly Correlates = Correlates;

    static readonly of = ({ white, luminance, surround, glare }: { readonly white: Color; readonly luminance: number; readonly surround: number; readonly glare: number }, background: Color): ViewingConditions => {
        const relative = background.luminance() / white.luminance();
        return ViewingConditions.make({ white, adapting: luminance * relative, background: relative, surround: surround / luminance, glare, adaptation: { _tag: 'Partial' } });
    };

    static readonly srgb = ViewingConditions.of({ white: Color.of(spaces.sRGB, [1, 1, 1]), luminance: 80, surround: (64 * 0.2) / Math.PI, glare: 0.01 }, Color.of(spaces.sRGB_Linear, [0.2, 0.2, 0.2]));

    withBackground(background: Color): ViewingConditions {
        const luminance = this.adapting / this.background;
        return ViewingConditions.of({ white: this.white, luminance, surround: this.surround * luminance, glare: this.glare }, background);
    }

    // --- [APPEARANCE]

    correlates(color: Color, { _tag }: (typeof ViewingConditions.Model)['Type'] = DEFAULT_MODEL): typeof Correlates.Type {
        return Correlates.make(MODELS[_tag].forward(tristimulus(color), viewingEnvironment(this)), { disableChecks: true });
    }

    toColor(correlates: Cam16Input, { _tag }: (typeof ViewingConditions.Model)['Type'] = DEFAULT_MODEL): Color {
        return Color.fromPlain({ space: spaces.XYZ_D65, coords: MODELS[_tag].inverse(correlates, viewingEnvironment(this)), alpha: 1 });
    }

    toGamut({ J, M, h }: Pick<typeof Correlates.Type, 'J' | 'M' | 'h'>, space: ColorSpace, resolution?: number): Color {
        const at = (colorfulness: number) => MODELS.Cam16.inverse({ J, M: colorfulness, h }, viewingEnvironment(this));
        const held = Color.solve(at, (xyz) => space.inGamut(spaces.XYZ_D65.to(space, xyz)), { start: M, end: 0, resolution });
        const color = (xyz: readonly [number, number, number]) => Color.fromPlain({ space, coords: triple(spaces.XYZ_D65.to(space, triple(xyz)).map((coord) => coord ?? 0)), alpha: 1 });
        return Option.match(held, { onNone: () => color(at(0)).toGamut({ space }), onSome: color });
    }

    // --- [UNIFORM_SPACE]

    ucs(color: Color): readonly [number, number, number] {
        const { J, M, h } = this.correlates(color);
        const { lightness, colorfulness } = UNIFORM;
        const angle = (h * Math.PI) / 180;
        const radius = Math.log1p(colorfulness * M) / colorfulness;
        return [((1 + 100 * lightness) * J) / (1 + lightness * J), radius * Math.cos(angle), radius * Math.sin(angle)];
    }

    difference(a: Color, b: Color): number {
        return Math.hypot(...Array.zipWith(this.ucs(a), this.ucs(b), Number.subtract));
    }

    // --- [OPTICS]

    seen(color: Color): Color {
        return optics(this).seen(color);
    }

    unseen(color: Color): Color {
        return optics(this).unseen(color);
    }

    view(): (color: Color) => Color {
        return optics(this).view;
    }

    distance(from: Color, to: Color, method: Methods = 'OK'): number {
        const { seen } = optics(this);
        return seen(from).deltaE(seen(to), method);
    }

    toward(from: Color, to: Color, step: number): Color {
        const { seen, unseen } = optics(this);
        const start = seen(from);
        const end = seen(to);
        const span = start.deltaE(end, 'OK');
        return unseen(start.mix(end, { ratio: span > 0 ? Color.clampUnit(step / span) : 0 }));
    }

    tint(ink: Color, minimum: number, grounds: readonly Color[]): Color {
        const { seenLab } = optics(this);
        const { sRGB } = spaces;
        const top = coordinates(ink, sRGB);
        const covered = grounds.map((ground) => {
            const base = coordinates(ground, sRGB);
            const start = seenLab(sRGB.to(spaces.XYZ_D65, base));
            return (alpha: number) => Math.hypot(...Array.zipWith(start, seenLab(sRGB.to(spaces.XYZ_D65, triple(Array.zipWith(base, top, (from, into) => from + (into - from) * alpha)))), Number.subtract));
        });
        return ink.withAlpha(
            Option.getOrElse(
                Color.solve(Function.identity<number>, (alpha) => covered.every((shift) => shift(alpha) >= minimum), { start: 0, end: 1 }),
                () => 1,
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const veil = (white: Color, ratio: number) => {
    const [wx, wy, wz] = white.to(spaces.XYZ_D65).coords;
    const whiteOpaque = (white.alpha ?? 1) >= 1;
    return (color: Color): Color =>
        (color.alpha ?? 1) < 1 || !whiteOpaque
            ? color.mix(white, { ratio, space: spaces.XYZ_D65 })
            : pipe(color.to(spaces.XYZ_D65), ({ coords: [x, y, z] }) => Color.fromPlain({ space: spaces.XYZ_D65, coords: [(x ?? 0) * (1 - ratio) + (wx ?? 1) * ratio, (y ?? 0) * (1 - ratio) + (wy ?? 1) * ratio, (z ?? 0) * (1 - ratio) + (wz ?? 1) * ratio], alpha: 1 }));
};

const optics = Function.memoize(({ white, glare }: ViewingConditions): { readonly seen: (color: Color) => Color; readonly unseen: (color: Color) => Color; readonly view: (color: Color) => Color; readonly seenLab: (xyz: readonly (number | null)[]) => readonly number[] } => {
    const ratio = glare / (1 + glare);
    const seen = veil(white, ratio);
    const light = tristimulus(white);
    const seenLab = (xyz: readonly (number | null)[]) => spaces.XYZ_D65.to(spaces.OKLab, triple(Array.zipWith(xyz, light, (coord, veiled) => (coord ?? 0) * (1 - ratio) + veiled * ratio))).map((coord) => coord ?? 0);
    const unseen = veil(white, -glare);
    const reference = glare === ViewingConditions.srgb.glare && white.equals(ViewingConditions.srgb.white) ? undefined : optics(ViewingConditions.srgb).unseen;
    const view = reference === undefined ? Function.identity<Color> : Function.memoize((color: Color): Color => reference(seen(color)));
    return { seen, unseen, view, seenLab };
});

const viewingEnvironment = Function.memoize((conditions: ViewingConditions): Cam16Environment => {
    const white = tristimulus(conditions.white);
    return environment(white, conditions.adapting, conditions.background * white[1] * 100, category(conditions.surround), ViewingConditions.fields.adaptation.guards.Discounted(conditions.adaptation));
});

const triple = ([first = 0, second = 0, third = 0]: readonly number[]): [number, number, number] => [first, second, third];

const coneResponse = (xyz: readonly number[], { dRgb, fl }: Cam16Environment) =>
    adapt(
        triple(
            Array.zipWith(
                multiplyMatrices(
                    cat16,
                    xyz.map((coord) => coord * 100),
                ),
                dRgb,
                Number.multiply,
            ),
        ),
        fl,
    );

const achromatic = ([r, g, b]: readonly [number, number, number]) => 2 * r + g + 0.05 * b;

const colorfulnessScale = (angle: number, { nc }: Cam16Environment) => 43 * nc * (1 + Number.sumAll(ECCENTRICITY.map(([cosine, sine], index) => cosine * Math.cos((index + 1) * angle) + sine * Math.sin((index + 1) * angle))));

const category = Match.type<number>().pipe(
    Match.when(0, () => 'dark' as const),
    Match.when(Number.isLessThan(0.2), () => 'dim' as const),
    Match.orElse(() => 'average' as const),
);

const coordinates = (color: Color, space: ColorSpace): [number, number, number] => triple(color.to(space).coords.map((coord) => coord ?? 0));

const tristimulus = (color: Color): [number, number, number] => coordinates(color, spaces.XYZ_D65);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ViewingConditions };
