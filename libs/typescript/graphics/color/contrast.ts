import * as ColorJs from 'colorjs.io/fn';
import { Array, Match, Number, Option, Order, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';
import { Space } from '#/space';

// --- [TYPES] ---------------------------------------------------------------------------

type Algorithm = keyof typeof ALGORITHMS;
type WcagLevel = 'AAA' | 'AA' | 'fail';
type TextSize = 'normal' | 'large';
type Direction = 'auto' | 'lighter' | 'darker';

interface Contrast {
    readonly Algorithm: Algorithm;
    readonly WcagLevel: WcagLevel;
    readonly TextSize: TextSize;
    readonly Direction: Direction;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALGORITHMS = { wcag: 'WCAG21', apca: 'APCA', michelson: 'Michelson', weber: 'Weber', lstar: 'Lstar', 'delta-phi': 'DeltaPhi' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Algorithm = Schema.Literals(Struct.keys(ALGORITHMS));
const WcagLevel = Schema.Literals<readonly WcagLevel[]>(['AAA', 'AA', 'fail']);
const TextSize = Schema.Literals<readonly TextSize[]>(['normal', 'large']);
const Direction = Schema.Literals<readonly Direction[]>(['auto', 'lighter', 'darker']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const clampSrgbNonNegative = (color: Color): Color => {
    const srgb = color.to('srgb');
    return Color.of('srgb', [Math.max(0, srgb.coords[0] ?? 0), Math.max(0, srgb.coords[1] ?? 0), Math.max(0, srgb.coords[2] ?? 0)], srgb.alpha);
};

const measure = (foreground: Color, background: Color, algorithm: Algorithm = 'wcag'): number => {
    const bg = background.withAlpha(1);
    const fg = Mix.compositeOver(foreground, bg);
    const [b, f] = algorithm === 'apca' ? [clampSrgbNonNegative(bg), clampSrgbNonNegative(fg)] : [bg, fg];
    return ColorJs.contrast(b.toPlain(), f.toPlain(), ALGORITHMS[algorithm]);
};

const meetsTarget = (score: number, target: number, algorithm: 'wcag' | 'apca'): boolean => {
    const apcaMatch = target < 0 ? score <= target : score >= target;
    return algorithm === 'apca' ? apcaMatch : score >= Math.abs(target);
};

const wcagLevel = (foreground: Color, background: Color, size: TextSize = 'normal'): WcagLevel => {
    const ratio = measure(foreground, background, 'wcag');
    const [aa, aaa] = size === 'large' ? [3, 4.5] : [4.5, 7];
    const pass = ratio >= aa ? 'AA' : 'fail';
    return ratio >= aaa ? 'AAA' : pass;
};

const mapToBounded = (color: Color, space: Color['space']): Color => {
    const boundedSpace: Color['space'] = Space.describe(space).isUnbounded ? 'srgb' : space;
    const mapped = Gamut.map(color, { space: boundedSpace, method: 'css' });
    return boundedSpace === space ? mapped : mapped.to(space);
};

const solve = (foreground: Color, background: Color, options: { readonly target: number; readonly algorithm?: 'wcag' | 'apca'; readonly space?: Color['space']; readonly prefer?: Direction }): Option.Option<Color> => {
    const [algorithm, space, prefer, bg] = [options.algorithm ?? 'wcag', options.space ?? 'srgb', options.prefer ?? 'auto', background.withAlpha(1)];
    const [rawL, rawC, hue] = foreground.to('oklch').coords;
    const [startL, chroma] = [Color.clampUnit(rawL ?? 0.5), rawC ?? 0];
    const candidateAt = (l: number) => mapToBounded(Color.of('oklch', [l, chroma, hue], foreground.alpha), space);
    const satisfies = (color: Color) => meetsTarget(measure(color, bg, algorithm), options.target, algorithm);
    const searchBound = (extreme: number): Option.Option<{ readonly l: number; readonly color: Color }> =>
        Option.liftPredicate(candidateAt(extreme), satisfies).pipe(
            Option.map((edge) => {
                const state = Array.range(1, 28).reduce<{ readonly pass: number; readonly fail: number; readonly color: Color }>(
                    (acc) => {
                        const mid = (acc.pass + acc.fail) / 2;
                        const probe = candidateAt(mid);
                        return satisfies(probe) ? { pass: mid, fail: acc.fail, color: probe } : { pass: acc.pass, fail: mid, color: acc.color };
                    },
                    { pass: extreme, fail: startL, color: edge },
                );
                return { l: state.pass, color: state.color };
            }),
        );

    return Option.liftPredicate(candidateAt(startL), satisfies).pipe(
        Option.orElse(() => {
            const candidates = Array.getSomes([prefer === 'lighter' ? Option.none() : searchBound(0), prefer === 'darker' ? Option.none() : searchBound(1)]);
            return Array.match(candidates, {
                onEmpty: () => Option.none<Color>(),
                onNonEmpty: (nonEmpty) =>
                    Option.some(
                        Array.min(
                            nonEmpty,
                            Order.mapInput(Number.Order, ({ l }) => Math.abs(l - startL)),
                        ).color,
                    ),
            });
        }),
    );
};

const pickBestExtreme = (background: Color, algorithm: 'wcag' | 'apca', space: Color['space'], target: number, prefer: Direction): Color => {
    const black = mapToBounded(Color.of('oklch', [0, 0, null]), space);
    const white = mapToBounded(Color.of('oklch', [1, 0, null]), space);
    return Match.value(prefer).pipe(
        Match.when('darker', () => black),
        Match.when('lighter', () => white),
        Match.orElse(() => {
            const sign = algorithm === 'apca' && target < 0 ? -1 : 1;
            return sign * measure(black, background, algorithm) >= sign * measure(white, background, algorithm) ? black : white;
        }),
    );
};

const ensure = (foreground: Color, background: Color, options: { readonly target: number; readonly algorithm?: 'wcag' | 'apca'; readonly space?: Color['space']; readonly prefer?: Direction; readonly fallback?: 'keep' | 'extreme' }): Color => {
    const [algorithm, space, prefer, bg] = [options.algorithm ?? 'wcag', options.space ?? 'srgb', options.prefer ?? 'auto', background.withAlpha(1)];
    const mapped = mapToBounded(Mix.compositeOver(foreground, bg), space);
    const fallback = () => (options.fallback === 'extreme' ? pickBestExtreme(bg, algorithm, space, options.target, prefer) : mapped);
    return meetsTarget(measure(mapped, bg, algorithm), options.target, algorithm) ? mapped : Option.getOrElse(solve(mapped, bg, { target: options.target, algorithm, space, prefer }), fallback);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Contrast = { Algorithm, WcagLevel, TextSize, Direction, measure, wcagLevel, solve, ensure } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Contrast };
