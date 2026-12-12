import colorSpace from 'color-space';
import { fromHellwig2022, toHellwig2022 } from 'color-space/hellwig2022';
import { type Methods, spaces } from 'colorjs.io/fn';
import { type Cam16Environment, type Cam16Input, type Cam16Object, environment, fromCam16, toCam16 } from 'colorjs.io/src/spaces/cam16.js';
import { Array, Function, Match, Number, Option, Record, Schema, Struct, pipe } from 'effect';
import { Color } from '#/color';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODELS = {
    Cam16: { forward: toCam16, inverse: fromCam16 },
    Hellwig2022: {
        forward: ([x, y, z], env) => toHellwig2022([x * 100, y * 100, z * 100], env),
        inverse: (correlates, env) => {
            const [x, y, z] = fromHellwig2022(correlates, env);
            return [x / 100, y / 100, z / 100];
        },
    },
} as const satisfies Record<string, { forward(xyz: [number, number, number], env: Cam16Environment): Cam16Object; inverse(correlates: Cam16Input, env: Cam16Environment): [number, number, number] }>;

const DEFAULT_MODEL = { _tag: 'Cam16' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Share = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

class Correlates extends Schema.Opaque<Correlates>()(Schema.Struct(Struct.Record(['J', 'C', 'h', 's', 'Q', 'M', 'H'], Schema.Finite))) {}

class ViewingConditions extends Schema.Class<ViewingConditions, { readonly brand: unique symbol }>('ViewingConditions')({
    white: Color,
    adapting: Schema.Finite.check(Schema.isGreaterThan(0)),
    background: Share,
    surround: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    glare: Share,
    adaptation: Schema.TaggedUnion({ Discounted: {}, Partial: {} }),
}) {
    // --- [SCHEMAS]

    static readonly Model = Schema.TaggedUnion(Record.map(MODELS, () => ({})));

    static readonly Correlates = Correlates;

    // --- [CONSTRUCTORS]

    static readonly of = ({ white, luminance, surround, glare }: { readonly white: Color; readonly luminance: number; readonly surround: number; readonly glare: number }, background: Color): ViewingConditions => {
        const relative = background.luminance() / white.luminance();
        return ViewingConditions.make({ white, adapting: luminance * relative, background: relative, surround: surround / luminance, glare, adaptation: { _tag: 'Partial' } });
    };

    static readonly srgb = ViewingConditions.of({ white: Color.of(spaces.sRGB, [1, 1, 1]), luminance: 80, surround: (64 * 0.2) / Math.PI, glare: 0.01 }, Color.of(spaces.sRGB_Linear, [0.2, 0.2, 0.2]));

    // --- [CORRELATES]

    correlates(color: Color, { _tag }: (typeof ViewingConditions.Model)['Type'] = DEFAULT_MODEL): Correlates {
        return Correlates.make(MODELS[_tag].forward(tristimulus(color), viewingEnvironment(this)), { disableChecks: true });
    }

    toColor(correlates: Cam16Input, { _tag }: (typeof ViewingConditions.Model)['Type'] = DEFAULT_MODEL): Color {
        return Color.fromPlain({ space: spaces.XYZ_D65, coords: MODELS[_tag].inverse(correlates, viewingEnvironment(this)), alpha: 1 });
    }

    // --- [UNIFORM]

    ucs(color: Color): readonly [number, number, number] {
        const { J, M, h } = this.correlates(color);
        const [lightness = Number.Number.NaN, a = Number.Number.NaN, b = Number.Number.NaN] = colorSpace.cam16['cam16-ucs'](J, M, h);
        return [lightness, a, b];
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
        const span = this.distance(from, to);
        return unseen(seen(from).mix(seen(to), { ratio: span > 0 ? Color.clampUnit(step / span) : 0 }));
    }

    wash(ink: Color, minimum: number, grounds: readonly Color[]): Color {
        const { seen } = optics(this);
        const seenGrounds = grounds.map((ground) => ({ ground, seen: seen(ground) }));
        return Option.getOrElse(
            Color.solve(
                (alpha) => ink.withAlpha(alpha),
                (washed) => seenGrounds.every(({ ground, seen: seenGround }) => seenGround.deltaE(seen(washed.compositeOver(ground)), 'OK') >= minimum),
                { start: 0, end: 1 },
            ),
            () => ink.withAlpha(1),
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
            : pipe(color.to(spaces.XYZ_D65), ({ coords: [x, y, z] }) =>
                  Color.fromPlain({
                      space: spaces.XYZ_D65,
                      coords: [(x ?? 0) * (1 - ratio) + (wx ?? 1) * ratio, (y ?? 0) * (1 - ratio) + (wy ?? 1) * ratio, (z ?? 0) * (1 - ratio) + (wz ?? 1) * ratio],
                      alpha: 1,
                  }),
              );
};

const optics = Function.memoize(({ white, glare }: ViewingConditions): { readonly seen: (color: Color) => Color; readonly unseen: (color: Color) => Color; readonly view: (color: Color) => Color } => {
    const seen = veil(white, glare / (1 + glare));
    const unseen = veil(white, -glare);
    const reference = glare === ViewingConditions.srgb.glare && white.equals(ViewingConditions.srgb.white) ? undefined : optics(ViewingConditions.srgb).unseen;
    const view = reference === undefined ? Function.identity<Color> : Function.memoize((color: Color): Color => reference(seen(color)));
    return { seen, unseen, view };
});

const viewingEnvironment = Function.memoize((conditions: ViewingConditions): Cam16Environment => {
    const white = tristimulus(conditions.white);
    return environment(white, conditions.adapting, conditions.background * white[1] * 100, category(conditions.surround), ViewingConditions.fields.adaptation.guards.Discounted(conditions.adaptation));
});

const category = Match.type<number>().pipe(
    Match.when(0, () => 'dark' as const),
    Match.when(Number.isLessThan(0.2), () => 'dim' as const),
    Match.orElse(() => 'average' as const),
);

const tristimulus = (color: Color): [number, number, number] => {
    const [x, y, z] = color.to(spaces.XYZ_D65).coords;
    return [x ?? 0, y ?? 0, z ?? 0];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ViewingConditions };
