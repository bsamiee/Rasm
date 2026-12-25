import { type ColorSpace, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Function, Iterable, Number, Option, Order, Record, pipe } from 'effect';
import { Color } from '#/color';
import { Deficiency } from '#/vision/deficiency';

// --- [VALUES] --------------------------------------------------------------------------

const CANDIDATES = { tones: 12, orders: 48, drifts: [0, 1 / 8, -1 / 8, 1 / 4, -1 / 4] };

// --- [TYPES] ---------------------------------------------------------------------------

type Surface = { readonly backdrops: Array.NonEmptyReadonlyArray<Color>; readonly lightness: { readonly minimum: number; readonly maximum: number }; readonly level?: typeof Color.Contrast.Type | undefined; readonly view?: Parameters<Color['margin']>[2] };

type Settings = { readonly count: number; readonly gamut: ColorSpace; readonly chroma: { readonly minimum: number; readonly target: number }; readonly separation: { readonly normal: number; readonly deficient: number }; readonly deficiencies: readonly Deficiency[]; readonly anyOrder: number };

// --- [OPERATIONS] ----------------------------------------------------------------------

const categoricalPalette = <Name extends string>(
    seed: Color,
    surfaces: Record.ReadonlyRecord<Name, Surface>,
    { count = 8, gamut = spaces.sRGB, chroma = { minimum: 0.1, target: 0.17 }, separation = { normal: 0.15, deficient: 0.08 }, deficiencies = DICHROMACIES, anyOrder = 3 }: { readonly [Setting in keyof Settings]?: Settings[Setting] | undefined } = {},
): readonly Record.ReadonlyRecord<Name, Color>[] => {
    const names = Record.keys(surfaces);
    const hue = Array.lastNonEmpty(seed.to(spaces.OKLCH).coords);
    const slots = hue === null ? grays(Record.values(surfaces), { count, gamut, separation }) : hues(hue, Record.values(surfaces), { count, gamut, chroma, separation, deficiencies, anyOrder });
    return slots.map((colors) => Record.map(surfaces, (_surface, name) => Array.getUnsafe(colors, names.indexOf(name))));
};

const grays = (surfaces: readonly Surface[], { count, gamut, separation }: Pick<Settings, 'count' | 'gamut' | 'separation'>): readonly (readonly Color[])[] => {
    const ends = surfaces.map(({ backdrops, level = Color.levels.ui, view }) => {
        const ground = Array.headNonEmpty(backdrops);
        const faintest = ground.withOklch({ chroma: Function.constant(0) }, gamut).withContrast(backdrops, { level, gamut, view });
        const pole = faintest.luminance() > ground.luminance() ? 1 : 0;
        return { faintest, farthest: Color.of(gamut, [pole, pole, pole]) };
    });
    const reach = Number.ReducerMin.combineAll(ends.map(({ faintest, farthest }) => faintest.deltaE(farthest, 'OK')));
    const steps = Number.min(Math.floor(reach / separation.normal), count - 1);
    return Array.makeBy(steps + 1, (step) => ends.map(({ faintest, farthest }) => faintest.mix(farthest, { ratio: step / Number.max(steps, 1) }).to(gamut)));
};

const hues = (hue: number, surfaces: readonly Surface[], { count, gamut, chroma, separation, deficiencies, anyOrder }: Settings): readonly (readonly Color[])[] => {
    const visions = Function.memoize((color: Color) => [{ seen: color, minimum: separation.normal }, ...deficiencies.map((deficiency) => ({ seen: Deficiency.simulate(deficiency, color), minimum: separation.deficient }))]);
    const apart = (a: Color, b: Color) => Number.ReducerMin.combineAll(Array.zipWith(visions(a), visions(b), (left, right) => left.seen.deltaE(right.seen, 'OK') / left.minimum));
    const candidates = (turn: number) =>
        surfaces.map(({ backdrops, lightness: { minimum, maximum }, level = Color.levels.ui, view }) =>
            Array.makeBy(CANDIDATES.tones, (tone) => Color.of(spaces.OKLCH, [minimum + ((maximum - minimum) * (tone + 0.5)) / CANDIDATES.tones, chroma.target, constrain(hue + turn * 360)]).withOklch({}, gamut)).filter((color) => (color.coords[1] ?? 0) >= chroma.minimum && color.meetsMinimum(backdrops, level, view)),
        );
    const families = Array.makeBy(count, (family) =>
        Option.getOrElse(
            Iterable.findFirst(
                Iterable.map(CANDIDATES.drifts, (drift) => candidates((family + drift) / count)),
                (tones) => tones.every(Array.isArrayNonEmpty),
            ),
            () => surfaces.map(() => Array.empty<Color>()),
        ),
    );
    const openings = families.map((family, at) => Array.getSomes(Array.makeBy(CANDIDATES.tones, (tone) => Option.map(Option.all(family.map((tones) => Array.get(tones, tone))), (first) => ({ used: [at], slots: [first], weakest: Number.Number.POSITIVE_INFINITY, total: 0 }))))).find((starts) => starts.length > 0);
    const grown = Array.scan(Array.drop(families.keys(), 1), openings ?? [], (series, placed) =>
        pipe(
            Array.cartesian(series, [...families.entries()]),
            Array.filter(([{ used }, [at]]) => !used.includes(at)),
            Array.flatMap(([{ used, slots, weakest, total }, [at, family]]) => {
                const against = placed < anyOrder ? slots : slots.slice(-1);
                return Option.all(
                    family.map((tones, surface) =>
                        Option.map(Option.liftPredicate(tones, Array.isArrayNonEmpty), (held) =>
                            Array.max(
                                Array.map(held, (color) => ({ color, gap: Number.ReducerMin.combineAll(against.map((slot) => apart(Array.getUnsafe(slot, surface), color))) })),
                                BY_GAP,
                            ),
                        ),
                    ),
                ).pipe(
                    Option.map((next) => {
                        const gaps = next.map(({ gap }) => gap);
                        return { used: [...used, at], slots: [...slots, next.map(({ color }) => color)], weakest: Number.min(weakest, Number.ReducerMin.combineAll(gaps)), total: total + Number.sumAll(gaps.map(Number.clamp({ minimum: 0, maximum: 2 }))) };
                    }),
                    Option.toArray,
                );
            }),
            Array.sort(BY_SEPARATION),
            Array.take(CANDIDATES.orders),
        ),
    );
    return Array.findLast(grown, (series) => series.some(({ weakest }) => weakest >= 1)).pipe(Option.flatMap(Array.head), Option.match({ onNone: () => [], onSome: ({ slots }) => slots }));
};

const BY_GAP = Order.mapInput(Number.Order, ({ gap }: { readonly gap: number }) => gap);

const BY_SEPARATION: Order.Order<{ readonly weakest: number; readonly total: number }> = Order.flip(Order.Struct({ weakest: Number.Order, total: Number.Order }));

const DICHROMACIES = Array.map(['L', 'M'] as const, (cone) => Deficiency.cases.Anomaly.make({ cone, severity: 1 }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { categoricalPalette };
