import { spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Function, Iterable, Number, Option, Order, Record, Result, pipe } from 'effect';
import { Color } from '#/color';
import { Deficiency } from '#/vision/deficiency';

// --- [VALUES] --------------------------------------------------------------------------

const CANDIDATES = { tones: 12, orders: 48, drifts: [0, 1 / 8, -1 / 8, 1 / 4, -1 / 4] };

// --- [TYPES] ---------------------------------------------------------------------------

type Mark = { readonly faintest: Color; readonly strongest: Color; readonly isLegible: (color: Color) => boolean };

type Settings = {
    readonly count: number;
    readonly hues?: Array.NonEmptyReadonlyArray<number> | undefined;
    readonly gamut: typeof Color.Gamut.Type;
    readonly chroma: { readonly minimum: number; readonly target: number };
    readonly separation: { readonly normal: number; readonly deficient: number };
    readonly deficiencies: readonly Deficiency[];
    readonly allPairsCount: number;
    readonly spread: number;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const categoricalPalette = <Name extends string>(
    seed: Color,
    surfaces: Record.ReadonlyRecord<Name, NonNullable<Parameters<Color['margin']>[1]> & { readonly backdrops: Array.NonEmptyReadonlyArray<Color> }>,
    { hues, count = 8, gamut = 'sRGB', chroma = { minimum: 0.1, target: 0.17 }, separation = { normal: 0.15, deficient: 0.08 }, deficiencies = DICHROMACIES, allPairsCount = 3, spread = 0.26 }: { readonly [Setting in keyof Settings]?: Settings[Setting] | undefined } = {},
): readonly Record.ReadonlyRecord<Name, Color>[] => {
    const { space } = Color.gamuts[gamut];
    const names = Record.keys(surfaces);
    const hue = Array.lastNonEmpty(seed.to(spaces.OKLCH).coords);
    const marks = Record.values(surfaces).map(({ backdrops, requirement = Color.contrastRequirements.ui, view }) => {
        const background = Array.headNonEmpty(backdrops);
        const neutral = background.withOklch({ chroma: Function.constant(0) }, space);
        const faintest = Result.getOrElse(neutral.withContrast(backdrops, { requirement, gamut: space, view }), ({ closest = neutral }) => closest);
        return { faintest, strongest: faintest.luminance() > background.luminance() ? Color.white : Color.black, isLegible: (color: Color) => color.meetsMinimum(backdrops, { requirement, view }) };
    });
    const settings = { count, hues, gamut, chroma, separation, deficiencies, allPairsCount, spread };
    const slots = hue === null && hues === undefined ? grays(marks, settings) : chromatic(hue ?? 0, marks, settings);
    return slots.map((colors) => Record.map(surfaces, (_surface, name) => Array.getUnsafe(colors, names.indexOf(name))));
};

const grays = (marks: readonly Mark[], { count, gamut, separation }: Settings): readonly (readonly Color[])[] => {
    const distance = Number.ReducerMin.combineAll(marks.map(({ faintest, strongest }) => faintest.deltaE(strongest, 'OK')));
    const steps = Number.min(Math.floor(distance / separation.normal), count - 1);
    return Array.makeBy(steps + 1, (step) => marks.map(({ faintest, strongest }) => faintest.mix(strongest, { ratio: step / Number.max(steps, 1) }).to(Color.gamuts[gamut].space)));
};

const chromatic = (hue: number, marks: readonly Mark[], { count, hues, gamut, chroma, separation, deficiencies, allPairsCount, spread }: Settings): readonly (readonly Color[])[] => {
    const visions = Function.memoize((color: Color) => [{ lab: color.components(spaces.OKLab), minimum: separation.normal }, ...deficiencies.map((deficiency) => ({ lab: Deficiency.simulate(deficiency, color).components(spaces.OKLab), minimum: separation.deficient }))]);
    const separationOf = Function.memoize((from: Color) => Function.memoize((into: Color) => Number.ReducerMin.combineAll(Array.zipWith(visions(from), visions(into), ({ lab: [l, a, b], minimum }, { lab: [x, y, z] }) => Math.hypot(l - x, a - y, b - z) / minimum))));
    const candidates = (familyHue: number) =>
        marks.map(({ faintest, strongest, isLegible }) =>
            Array.makeBy(CANDIDATES.tones, (tone) => faintest.mix(strongest, { ratio: (spread * (tone + 0.5)) / CANDIDATES.tones }))
                .map(({ coords: [lightness] }) => Color.of(spaces.OKLCH, [lightness, chroma.target, constrain(familyHue)]).withOklch({}, Color.gamuts[gamut].space))
                .filter((color) => (color.coords[1] ?? 0) >= chroma.minimum)
                .map((color) => color.quantize(Color.gamuts[gamut].space))
                .filter(isLegible),
        );
    const familyHues = hues ?? Array.makeBy(count, (family) => hue + (family * 360) / count);
    const families = Array.map(familyHues, (familyHue) =>
        Option.getOrElse(
            Iterable.findFirst(
                Iterable.map(CANDIDATES.drifts, (drift) => candidates(familyHue + (drift * 360) / familyHues.length)),
                (tones) => tones.every(Array.isArrayNonEmpty),
            ),
            () => marks.map(() => Array.empty<Color>()),
        ),
    );
    const openings = families
        .map((family, familyIndex) =>
            Array.getSomes(Array.makeBy(CANDIDATES.tones, (tone) => Option.map(Option.all(family.map((tones) => Array.get(tones, tone))), (first) => ({ familyIndexes: [familyIndex], slots: [first], weakest: Number.Number.POSITIVE_INFINITY, closest: Number.Number.POSITIVE_INFINITY, total: 0 })))),
        )
        .find((starts) => starts.length > 0);
    const palettes = Array.scan(Array.drop(families.keys(), 1), openings ?? [], (series, slotIndex) =>
        pipe(
            Array.cartesian(series, [...families.entries()]),
            Array.filter(([{ familyIndexes }, [familyIndex]]) => (hues === undefined ? !familyIndexes.includes(familyIndex) : familyIndex === slotIndex)),
            Array.flatMap(([{ familyIndexes, slots, weakest, closest, total }, [familyIndex, family]]) =>
                Option.all(
                    family.map((tones, mark) =>
                        Option.map(Option.liftPredicate(tones, Array.isArrayNonEmpty), (availableTones) =>
                            Array.min(
                                Array.map(availableTones, (color) => {
                                    const gaps = slots.map((slot) => separationOf(Array.getUnsafe(slot, mark))(color));
                                    const gap = Number.ReducerMin.combineAll(slotIndex < allPairsCount ? gaps : gaps.slice(-1));
                                    return { color, weakest: gap, closest: Number.ReducerMin.combineAll(gaps), total: Number.clamp(gap, { minimum: 0, maximum: 2 }) };
                                }),
                                BY_SEPARATION,
                            ),
                        ),
                    ),
                ).pipe(
                    Option.map((next) => ({
                        familyIndexes: [...familyIndexes, familyIndex],
                        slots: [...slots, next.map(({ color }) => color)],
                        weakest: Number.ReducerMin.combineAll([weakest, ...next.map((tone) => tone.weakest)]),
                        closest: Number.ReducerMin.combineAll([closest, ...next.map((tone) => tone.closest)]),
                        total: total + Number.sumAll(next.map((tone) => tone.total)),
                    })),
                    Option.toArray,
                ),
            ),
            Array.sort(BY_SEPARATION),
            Array.take(CANDIDATES.orders),
        ),
    );
    return Array.findLast(palettes, (series) => series.some(({ weakest }) => weakest >= 1)).pipe(Option.flatMap(Array.head), Option.match({ onNone: () => [], onSome: ({ slots }) => slots }));
};

const BY_SEPARATION: Order.Order<{ readonly weakest: number; readonly closest: number; readonly total: number }> = Order.flip(Order.Struct({ weakest: Order.mapInput(Number.Order, Number.min(1)), closest: Number.Order, total: Number.Order }));

const DICHROMACIES = Array.map(['L', 'M'] as const, (cone) => Deficiency.cases.Anomaly.make({ cone, severity: 1 }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { categoricalPalette };
