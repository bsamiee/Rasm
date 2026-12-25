import { degToRad, radToDeg } from '@texel/color';
import { type ColorSpace, type Methods, type RGBColorSpace, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { type Cam16Environment, type Cam16Input, type Cam16Object, M as MATRICES, adapt, environment, fromCam16, hueQuadrature, invHueQuadrature, toCam16, unadapt } from 'colorjs.io/src/spaces/cam16.js';
import { multiplyMatrices, spow, zdiv } from 'colorjs.io/src/util.js';
import { Array, Effect, Function, Match, Number, Option, Schema, Struct } from 'effect';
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
            const h = constrain(radToDeg(angle));
            return { J, C: (35 * M) / white, h, s: zdiv(100 * M, Q), Q, M, H: hueQuadrature(h) };
        },
        inverse: ({ J, Q, C, M, s, h, H }, env) => {
            const white = achromatic(coneResponse(env.refWhite, env));
            const brightness = Q ?? (J * white) / (50 * env.c);
            const angle = degToRad(h ?? invHueQuadrature(H));
            const radius = (M ?? (C === undefined ? (s * brightness) / 100 : (C * white) / 35)) / colorfulnessScale(angle, env);
            const response = multiplyMatrices(m1, [white * spow((brightness * env.c) / (2 * white), 1 / (env.c * env.z)), radius * Math.cos(angle), radius * Math.sin(angle)]).map((channel) => channel / 1403);
            return triple(multiplyMatrices(cat16Inv, Array.zipWith(unadapt(triple(response), env.fl), env.dRgbInv, Number.multiply)).map((channel) => channel / 100));
        },
    },
} as const satisfies Record<string, { forward(xyz: [number, number, number], env: Cam16Environment): Cam16Object; inverse(correlates: Cam16Input, env: Cam16Environment): [number, number, number] }>;

// --- [TYPES] ---------------------------------------------------------------------------

class ViewingConditions extends Schema.Class<ViewingConditions, { readonly brand: unique symbol }>('ViewingConditions')({
    white: Color,
    adaptingLuminance: Schema.Finite.check(Schema.isGreaterThan(0)),
    background: Color.UnitInterval,
    surround: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    glare: Color.UnitInterval,
    discounted: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
}) {
    static readonly Model = Schema.Literals(Struct.keys(MODELS));

    static readonly Correlates = Schema.Struct(Struct.Record(['J', 'C', 'h', 's', 'Q', 'M', 'H'], Schema.Finite));

    static readonly of = ({ white, luminance, surround, glare }: { readonly white: Color; readonly luminance: number; readonly surround: number; readonly glare: number }, background: Color): ViewingConditions => {
        const relative = background.luminance() / white.luminance();
        return ViewingConditions.make({ white, adaptingLuminance: luminance * relative, background: relative, surround: surround / luminance, glare });
    };

    static readonly srgb = ViewingConditions.of({ white: Color.white, luminance: 80, surround: (64 * 0.2) / Math.PI, glare: 0.01 }, Color.of(spaces.sRGB_Linear, [0.2, 0.2, 0.2]));

    withBackground(background: Color): ViewingConditions {
        const relative = background.luminance() / this.white.luminance();
        return ViewingConditions.make({ ...this, adaptingLuminance: (this.adaptingLuminance / this.background) * relative, background: relative });
    }

    // --- [APPEARANCE]

    correlates(color: Color, model: typeof ViewingConditions.Model.Type = 'Cam16'): typeof ViewingConditions.Correlates.Type {
        return MODELS[model].forward(color.components(spaces.XYZ_D65), viewingEnvironment(this));
    }

    toColor(correlates: Cam16Input, model: typeof ViewingConditions.Model.Type = 'Cam16'): Color {
        return Color.fromPlain({ space: spaces.XYZ_D65, coords: MODELS[model].inverse(correlates, viewingEnvironment(this)) });
    }

    toGamut({ J, M, h }: Pick<typeof ViewingConditions.Correlates.Type, 'J' | 'M' | 'h'>, space: ColorSpace, resolution?: number): Color {
        const toCoords = (colorfulness: number) => spaces.XYZ_D65.to(space, MODELS.Cam16.inverse({ J, M: colorfulness, h }, viewingEnvironment(this)));
        return Option.match(
            Color.solve(toCoords, (coords) => space.inGamut(coords), { start: M, end: 0, resolution }),
            { onNone: () => Color.fromPlain({ space, coords: toCoords(0) }).toGamut({ space }), onSome: (coords) => Color.fromPlain({ space, coords }) },
        );
    }

    // --- [UNIFORM_SPACE]

    ucs(color: Color): readonly [number, number, number] {
        const { J, M, h } = this.correlates(color);
        const angle = degToRad(h);
        const radius = Math.log1p(0.0228 * M) / 0.0228;
        return [(1.7 * J) / (1 + 0.007 * J), radius * Math.cos(angle), radius * Math.sin(angle)];
    }

    difference(a: Color, b: Color): number {
        return Math.hypot(...Array.zipWith(this.ucs(a), this.ucs(b), Number.subtract));
    }

    // --- [OPTICS]

    addGlare(color: Color): Color {
        return optics(this).add(color);
    }

    removeGlare(color: Color): Color {
        return optics(this).remove(color);
    }

    view(): (color: Color) => Color {
        return optics(this).view;
    }

    distance(from: Color, to: Color, method: Methods = 'OK'): number {
        return this.addGlare(from).deltaE(this.addGlare(to), method);
    }

    moveToward(from: Color, to: Color, step: number): Color {
        const start = this.addGlare(from);
        const end = this.addGlare(to);
        return this.removeGlare(start.mix(end, { ratio: Color.clampUnit(zdiv(step, start.deltaE(end, 'OK'))) }));
    }

    tint(ink: Color, minimum: number, backgrounds: readonly Color[], display?: RGBColorSpace): Color {
        const { addVeil } = optics(this);
        const space = display ?? spaces.sRGB;
        const quantize = display === undefined ? Function.identity<number> : (channel: number) => Math.round(channel * 255) / 255;
        const top = ink.components(space);
        const shifts = backgrounds.map((background) => {
            const base = background.components(space);
            const toVeiledLab = (alpha: number) => spaces.XYZ_D65.to(spaces.OKLab, addVeil(space.to(spaces.XYZ_D65, triple(Array.zipWith(base, top, (from, into) => quantize(from + (into - from) * alpha))))));
            const start = toVeiledLab(0);
            return (alpha: number) => Math.hypot(...Array.zipWith(start, toVeiledLab(alpha), (from, into) => (from ?? 0) - (into ?? 0)));
        });
        return ink.withAlpha(
            Option.getOrElse(
                Color.solve(Function.identity<number>, (alpha) => shifts.every((shift) => shift(alpha) >= minimum), { start: 0, end: 1, resolution: display === undefined ? undefined : 2 ** -10 }),
                () => 1,
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const optics = Function.memoize(({ white, glare }: ViewingConditions) => {
    const light = white.components(spaces.XYZ_D65);
    const veil = (share: number) => (xyz: readonly (number | null)[]) => triple(Array.zipWith(xyz, light, (component, glareComponent) => (component ?? 0) * (1 - share) + glareComponent * share));
    const applyVeil = (addVeil: ReturnType<typeof veil>) => (color: Color) => Color.fromPlain({ space: spaces.XYZ_D65, coords: addVeil(color.components(spaces.XYZ_D65)), alpha: color.alpha });
    const addVeil = veil(glare / (1 + glare));
    const add = applyVeil(addVeil);
    const { srgb } = ViewingConditions;
    return { addVeil, add, remove: applyVeil(veil(-glare)), view: glare === srgb.glare && white.equals(srgb.white) ? Function.identity<Color> : Function.memoize((color: Color) => srgb.removeGlare(add(color))) };
});

const viewingEnvironment = Function.memoize((conditions: ViewingConditions): Cam16Environment => {
    const white = conditions.white.components(spaces.XYZ_D65);
    return environment(white, conditions.adaptingLuminance, conditions.background * white[1] * 100, category(conditions.surround), conditions.discounted);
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { ViewingConditions };
