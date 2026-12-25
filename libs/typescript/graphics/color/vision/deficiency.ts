import lms from 'color-space/lms';
import spectrum from 'color-space/wavelength';
import { ColorSpace, type Methods, type PlainColorObject, spaces } from 'colorjs.io/fn';
import { inv, multiplyMatrices } from 'colorjs.io/src/util.js';
import { filterDeficiencyDeuter, filterDeficiencyProt } from 'culori/fn';
import { Array, Number, Order, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Color } from '#/color';
import { Bitmap } from '#/image/bitmap';

// --- [VALUES] --------------------------------------------------------------------------

const CONES = { L: { anchors: [475, 575], machado: filterDeficiencyProt }, M: { anchors: [475, 575], machado: filterDeficiencyDeuter }, S: { anchors: [485, 660], machado: undefined } } as const;

const REDISTRIBUTION = [
    [0, 0, 0],
    [0.7, 1, 0],
    [0.7, 0, 1],
];

const { matrix } = Schema.decodeUnknownSync(Schema.Struct({ matrix: Schema.Struct({ SS2000: Schema.Array(Schema.Finite) }) }))(lms);
const FUNDAMENTALS = Array.chunksOf(matrix.SS2000, Struct.keys(CONES).length);
const FUNDAMENTALS_INV = inv(FUNDAMENTALS);

const PROJECTIONS = Record.map(CONES, ({ anchors }, cone) => {
    const axis = Struct.keys(CONES).map((other) => (other === cone ? 1 : 0));
    return { axis, planes: Array.map(anchors, (wavelength) => inv([axis, multiplyMatrices(FUNDAMENTALS, spectrum.xyz(wavelength)), multiplyMatrices(FUNDAMENTALS, spaces.XYZ_D65.white)])) };
});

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

// --- [TYPES] ---------------------------------------------------------------------------

type Cone = keyof typeof CONES;

const Cone = Schema.Literals(Struct.keys(CONES));

const Severity = Schema.Literals([0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1]);

const Condition = Schema.TaggedUnion({ Dichromacy: { cone: Cone }, Anomaly: { cone: Cone, severity: Severity }, Monochromacy: {} });

type Deficiency = (typeof Condition)['Type'];

const Deficiency = Object.assign(Condition, {
    Severity,
    simulate,
    daltonize: (deficiency: Deficiency, color: Color): Color => {
        const linear = color.components(spaces.sRGB_Linear);
        const lostSignal = Array.zipWith(linear, simulate(deficiency, color).components(spaces.sRGB_Linear), Number.subtract);
        return Color.fromPlain({ space: spaces.sRGB_Linear, coords: Array.zipWith(linear, multiplyMatrices(REDISTRIBUTION, lostSignal), Number.sum), alpha: color.alpha }).to(color.space);
    },
    isConfusable: (a: Color, b: Color, { deficiencies = DICHROMACIES, distance = { method: 'OK', minimum: Color.jnd } }: { readonly deficiencies?: readonly Deficiency[]; readonly distance?: { readonly method: Methods; readonly minimum: number } } = {}): boolean =>
        deficiencies.some((deficiency) => simulate(deficiency, a).deltaE(simulate(deficiency, b), distance.method) < distance.minimum),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const DICHROMACIES = Cone.literals.map((cone) => Condition.cases.Dichromacy.make({ cone }));

function simulate(deficiency: Deficiency, input: Color): Color;
function simulate(deficiency: Deficiency, input: Bitmap): Bitmap;
function simulate(deficiency: Deficiency, input: Color | Bitmap): Color | Bitmap {
    const { space, map } = operator(deficiency);
    const transform = (plain: PlainColorObject): PlainColorObject => {
        const [first = 0, second = 0, third = 0] = map(Color.convert(plain.coords, plain.space, space));
        return { space: plain.space, coords: space.to(plain.space, [first, second, third]), alpha: plain.alpha };
    };
    return isBitmap(input) ? input.map(input.space, transform) : Color.fromPlain(transform(input.toPlain()));
}

const removeCone =
    (cone: Cone, severity: number) =>
    (cones: number[]): number[] => {
        const { axis, planes } = PROJECTIONS[cone];
        const [projection = 0] = Array.max(
            Array.map(planes, (plane) => multiplyMatrices(cones, plane)),
            Order.mapInput(Number.Order, ([, separation = 0]: number[]) => separation),
        );
        return Array.zipWith(cones, axis, (response, unit) => response - severity * projection * unit);
    };

const operator = Condition.match({
    Dichromacy: ({ cone }) => ({ space: LMS, map: removeCone(cone, 1) }),
    Anomaly: ({ cone, severity }) =>
        UndefinedOr.match(CONES[cone].machado, {
            onUndefined: () => ({ space: LMS, map: removeCone(cone, severity) }),
            onDefined: (filter) => {
                const machado = filter(severity);
                return {
                    space: spaces.sRGB_Linear,
                    map: ([r = 0, g = 0, b = 0]: number[]): number[] => {
                        const simulatedColor = machado({ mode: 'rgb', r, g, b });
                        return [simulatedColor.r, simulatedColor.g, simulatedColor.b];
                    },
                };
            },
        }),
    Monochromacy: () => ({ space: spaces.XYZ_D65, map: ([, luminance = 0]: number[]) => spaces.XYZ_D65.white.map((channel) => channel * luminance) }),
});

const isBitmap = Schema.is(Bitmap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Deficiency };
