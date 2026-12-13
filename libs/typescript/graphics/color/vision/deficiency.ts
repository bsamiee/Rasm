import lms from 'color-space/lms';
import { ColorSpace, type Methods, type PlainColorObject, spaces, to } from 'colorjs.io/fn';
import { inv, multiplyMatrices } from 'colorjs.io/src/util.js';
import { filterDeficiencyDeuter, filterDeficiencyProt } from 'culori/fn';
import { Array, Function, Number, Option, Order, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Color } from '#/color';
import { Raster } from '#/image/raster';

// --- [TYPES] ---------------------------------------------------------------------------

type Deficiency = (typeof Condition)['Type'];

type Cone = keyof typeof CONES;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONES = {
    L: { anchors: [475, 575], machado: Option.some(filterDeficiencyProt) },
    M: { anchors: [475, 575], machado: Option.some(filterDeficiencyDeuter) },
    S: { anchors: [485, 660], machado: Option.none() },
} as const satisfies Record<string, { readonly anchors: Array.NonEmptyReadonlyArray<number>; readonly machado: Option.Option<typeof filterDeficiencyProt> }>;

const REDISTRIBUTION = [
    [0, 0, 0],
    [0.7, 1, 0],
    [0.7, 0, 1],
];

// --- [SPACES] --------------------------------------------------------------------------

const FUNDAMENTALS = Array.chunksOf(lms.matrix.SS2000, Struct.keys(CONES).length);
const FUNDAMENTALS_INV = inv(FUNDAMENTALS);

const LMS = new ColorSpace({
    id: `${lms.name}-ss2000`,
    name: 'Stockman and Sharpe 2000 cone fundamentals',
    base: spaces.XYZ_D65,
    coords: Record.fromIterableWith(Struct.keys(CONES), (cone) => [cone, { name: cone }]),
    fromBase: (xyz) =>
        multiplyMatrices(
            FUNDAMENTALS,
            xyz.map((coord) => coord ?? 0),
        ),
    toBase: (cones) =>
        multiplyMatrices(
            FUNDAMENTALS_INV,
            cones.map((coord) => coord ?? 0),
        ),
});

// --- [MODELS] --------------------------------------------------------------------------

const Cone = Schema.Literals(Struct.keys(CONES));

const Severity = Schema.Literals([0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1]);

const Condition = Schema.TaggedUnion({
    Dichromacy: { cone: Cone },
    Anomaly: { cone: Cone, severity: Severity },
    Monochromacy: {},
});

const Deficiency = Object.assign(Condition, {
    Severity,
    simulate,
    daltonize: (deficiency: Deficiency, color: Color): Color => {
        const linear = color.to(spaces.sRGB_Linear);
        const error = Array.zipWith(linear.coords, Deficiency.simulate(deficiency, linear).coords, (held, seen) => (held ?? 0) - (seen ?? 0));
        const [r = 0, g = 0, b = 0] = Array.zipWith(linear.coords, multiplyMatrices(REDISTRIBUTION, error), (held, shift) => (held ?? 0) + shift);
        return Color.of(spaces.sRGB_Linear, [r, g, b], color.alpha).to(color.space);
    },
    isConfusable: (a: Color, b: Color, { deficiencies, distance = { method: 'OK', minimum: Color.jnd } }: { readonly deficiencies?: readonly Deficiency[]; readonly distance?: { readonly method: Methods; readonly minimum: number } } = {}): boolean =>
        UndefinedOr.match(deficiencies, {
            onUndefined: () => Array.zip(simulateDichromacies(a), simulateDichromacies(b)).some(([colorA, colorB]) => colorA.deltaE(colorB, distance.method) < distance.minimum),
            onDefined: (listed) => listed.some((deficiency) => Deficiency.simulate(deficiency, a).deltaE(Deficiency.simulate(deficiency, b), distance.method) < distance.minimum),
        }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const DICHROMACIES = Cone.literals.map((cone) => Condition.cases.Dichromacy.make({ cone }));

const simulateDichromacies = Function.memoize((color: Color): readonly Color[] => DICHROMACIES.map((deficiency) => Deficiency.simulate(deficiency, color)));

function simulate(deficiency: Deficiency, input: Color): Color;
function simulate(deficiency: Deficiency, input: Raster): Raster;
function simulate(deficiency: Deficiency, input: Color | Raster): Color | Raster {
    const { space, map } = operator(deficiency);
    const transform = (plain: PlainColorObject): PlainColorObject => {
        const [first = 0, second = 0, third = 0] = map(to(plain, space).coords.map((coord) => coord ?? 0));
        return to({ space, coords: [first, second, third], alpha: plain.alpha }, plain.space);
    };
    return isRaster(input) ? input.map(input.space, transform) : Color.fromPlain(transform(input.toPlain()));
}

const stimulus = (color: Color): number[] => color.to(LMS).coords.map((coord) => coord ?? 0);

const projections = Function.memoize((cones: typeof CONES) => {
    const white = stimulus(Color.of(spaces.XYZ_D65, spaces.XYZ_D65.white));
    return Record.map(cones, ({ anchors }, cone) => {
        const axis = Struct.keys(cones).map((other) => (other === cone ? 1 : 0));
        return { axis, planes: Array.map(anchors, (wavelength) => inv([axis, Color.fromWavelength(wavelength).pipe(Option.getOrThrow, stimulus), white])) };
    });
});

const deprived =
    (cone: Cone, severity: number) =>
    (cones: number[]): number[] => {
        const { axis, planes } = projections(CONES)[cone];
        const [along = 0] = Array.max(
            Array.map(planes, (plane) => multiplyMatrices(cones, plane)),
            Order.mapInput(Number.Order, ([, side = 0]: number[]) => side),
        );
        return Array.zipWith(cones, axis, (response, unit) => response - severity * along * unit);
    };

const operator = Condition.match({
    Dichromacy: ({ cone }) => ({ space: LMS, map: deprived(cone, 1) }),
    Anomaly: ({ cone, severity }) =>
        Option.match(CONES[cone].machado, {
            onNone: () => ({ space: LMS, map: deprived(cone, severity) }),
            onSome: (filter) => {
                const machado = filter(severity);
                return {
                    space: spaces.sRGB_Linear,
                    map: ([r = 0, g = 0, b = 0]: number[]): number[] => {
                        const seen = machado({ mode: 'rgb', r, g, b });
                        return [seen.r, seen.g, seen.b];
                    },
                };
            },
        }),
    Monochromacy: () => ({ space: spaces.XYZ_D65, map: ([, luminance = 0]: number[]) => spaces.XYZ_D65.white.map((channel) => channel * luminance) }),
});

const isRaster = Schema.is(Raster);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Deficiency };
