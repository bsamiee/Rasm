import { deltaEOK } from '@texel/color';
import { spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Function, Iterable, Number, Option, Order, Record, Result, pipe } from 'effect';
import { Color } from '#/color';
import { Deficiency } from '#/vision/deficiency';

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
    readonly search?: { readonly tones?: number; readonly orders?: number; readonly drifts?: readonly number[] } | undefined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const categoricalPalette = <Name extends string>(
    seed: Color,
    surfaces: Record.ReadonlyRecord<Name, NonNullable<Parameters<Color['margin']>[1]> & { readonly backdrops: Array.NonEmptyReadonlyArray<Color> }>,
    { hues, count = 8, gamut = 'sRGB', chroma = { minimum: 0.1, target: 0.17 }, separation = { normal: 0.15, deficient: 0.08 }, deficiencies = DICHROMACIES, allPairsCount = 3, spread = 0.26, search }: { readonly [Setting in keyof Settings]?: Settings[Setting] | undefined } = {},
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
    const settings = { count, hues, gamut, chroma, separation, deficiencies, allPairsCount, spread, search };
    const slots = hue === null && hues === undefined ? grays(marks, settings) : chromatic(hue ?? 0, marks, settings);
    return slots.map((colors) => Record.map(surfaces, (_surface, name) => Array.getUnsafe(colors, names.indexOf(name))));
};

const grays = (marks: readonly Mark[], { count, gamut, separation }: Settings): readonly (readonly Color[])[] => {
    const distance = Number.ReducerMin.combineAll(marks.map(({ faintest, strongest }) => faintest.deltaE(strongest, 'OK')));
    const steps = Number.min(Math.floor(distance / separation.normal), count - 1);
    return Array.makeBy(steps + 1, (step) => marks.map(({ faintest, strongest }) => faintest.mix(strongest, { ratio: step / Number.max(steps, 1) }).to(Color.gamuts[gamut].space)));
};

const chromatic = (hue: number, marks: readonly Mark[], { count, hues, gamut, chroma, separation, deficiencies, allPairsCount, spread, search }: Settings): readonly (readonly Color[])[] => {
    const { tones = 12, orders = 48, drifts = [0, 1 / 8, -1 / 8, 1 / 4, -1 / 4] } = search ?? {};
    const toneCount = Number.max(1, Math.floor(tones));
    const { space } = Color.gamuts[gamut];
    const visions = Function.memoize((color: Color) => [{ lab: color.components(spaces.OKLab), minimum: separation.normal }, ...deficiencies.map((deficiency) => ({ lab: Deficiency.simulate(deficiency, color).components(spaces.OKLab), minimum: separation.deficient }))]);
    const separationOf = Function.memoize((from: Color) => Function.memoize((into: Color) => Number.ReducerMin.combineAll(Array.zipWith(visions(from), visions(into), ({ lab, minimum }, other) => deltaEOK(lab, other.lab) / minimum))));
    const lightnesses = marks.map(({ faintest, strongest }) => {
        const sample = Color.interpolate(faintest, strongest);
        return Array.makeBy(toneCount, (tone) => sample((spread * (tone + 0.5)) / toneCount).coords[0]);
    });
    const candidates = (familyHue: number) =>
        Array.zipWith(marks, lightnesses, ({ isLegible }, levels) =>
            levels
                .map((lightness) => Color.of(spaces.OKLCH, [lightness, chroma.target, constrain(familyHue)]).withOklch({}, space))
                .filter((color) => (color.coords[1] ?? 0) >= chroma.minimum)
                .map((color) => color.quantize(space))
                .filter(isLegible),
        );
    const familyHues = hues ?? Array.makeBy(count, (family) => hue + (family * 360) / count);
    const families = Array.map(familyHues, (familyHue) =>
        Option.getOrElse(
            Iterable.findFirst(
                Iterable.map(drifts, (drift) => candidates(familyHue + (drift * 360) / familyHues.length)),
                (family) => family.every(Array.isArrayNonEmpty),
            ),
            () => marks.map(() => Array.empty<Color>()),
        ),
    );
    const openings = families
        .values()
        .map((family, familyIndex) => Array.getSomes(Array.makeBy(toneCount, (tone) => Option.map(Option.all(family.map((levels) => Array.get(levels, tone))), (first) => ({ familyIndexes: [familyIndex], slots: [first], weakest: Number.Number.POSITIVE_INFINITY, closest: Number.Number.POSITIVE_INFINITY, total: 0 })))))
        .find((starts) => starts.length > 0);
    const palettes = Array.scan(Array.drop(families.keys(), 1), openings ?? [], (series, slotIndex) =>
        pipe(
            Array.cartesian(series, [...families.entries()]),
            Array.filter(([{ familyIndexes }, [familyIndex]]) => (hues === undefined ? !familyIndexes.includes(familyIndex) : familyIndex === slotIndex)),
            Array.flatMap(([{ familyIndexes, slots, weakest, closest, total }, [familyIndex, family]]) =>
                Option.all(
                    family.map((levels, mark) =>
                        Option.map(Option.liftPredicate(levels, Array.isArrayNonEmpty), (availableTones) =>
                            Array.min(
                                Array.map(availableTones, (color) => {
                                    const gaps = slots.map((slot) => separationOf(Array.getUnsafe(slot, mark))(color));
                                    const nearest = Number.ReducerMin.combineAll(gaps);
                                    const gap = slotIndex < allPairsCount ? nearest : (gaps.at(-1) ?? nearest);
                                    return { color, weakest: gap, closest: nearest, total: Number.clamp(gap, { minimum: 0, maximum: 2 }) };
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
            Array.take(orders),
        ),
    );
    return Array.findLast(palettes, (series) => series.some(({ weakest }) => weakest >= 1)).pipe(Option.flatMap(Array.head), Option.match({ onNone: () => [], onSome: ({ slots }) => slots }));
};

const BY_SEPARATION: Order.Order<{ readonly weakest: number; readonly closest: number; readonly total: number }> = Order.flip(Order.Struct({ weakest: Order.mapInput(Number.Order, Number.min(1)), closest: Number.Order, total: Number.Order }));

const DICHROMACIES = Array.map(['L', 'M'] as const, (cone) => Deficiency.cases.Anomaly.make({ cone, severity: 1 }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { categoricalPalette };
