import { type Algorithms, contrast } from 'colorjs.io/fn';
import { Array, Function, Number, Option, Order, Record } from 'effect';
import { Color } from '#/color';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';

// --- [TYPES] ---------------------------------------------------------------------------

interface Target {
    readonly target: number;
    readonly algorithm?: Algorithms;
    readonly space?: Color['space'];
    readonly prefer?: 'darker' | 'lighter';
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LEVELS = { normal: { AAA: 7, AA: 4.5 }, large: { AAA: 4.5, AA: 3 } } as const;

const EXTREMES = { darker: 0, lighter: 1 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const nonNegative = (color: Color): Color => {
    const [r, g, b] = color.to('srgb').coords;
    return Color.of('srgb', [Math.max(0, r ?? 0), Math.max(0, g ?? 0), Math.max(0, b ?? 0)], color.alpha);
};

const measure = (foreground: Color, background: Color, algorithm: Algorithms = 'WCAG21'): number => {
    const backdrop = background.withAlpha(1);
    const prepare = algorithm === 'APCA' ? nonNegative : Function.identity<Color>;
    return contrast(prepare(backdrop).toPlain(), prepare(Mix.compositeOver(foreground, backdrop)).toPlain(), algorithm);
};

const level = (foreground: Color, background: Color, size: 'normal' | 'large' = 'normal') => {
    const ratio = measure(foreground, background);
    return Option.map(
        Record.findFirst(LEVELS[size], (minimum) => ratio >= minimum),
        ([name]) => name,
    );
};

const strength =
    ({ target, algorithm = 'WCAG21' }: Target) =>
    (score: number) =>
        algorithm === 'APCA' && target < 0 ? -score : score;

const bounded = (color: Color, space: Color['space']): Color => (Color.describe(space).isUnbounded ? Gamut.map(color, { space: 'srgb' }).to(space) : Gamut.map(color, { space }));

const solve = (foreground: Color, background: Color, options: Target): Option.Option<Color> => {
    const { algorithm = 'WCAG21', space = 'srgb', prefer } = options;
    const backdrop = background.withAlpha(1);
    const [lightness, chroma, hue] = foreground.to('oklch').coords;
    const start = Color.clampUnit(lightness ?? 0.5);
    const at = (l: number) => bounded(Color.of('oklch', [l, chroma ?? 0, hue], foreground.alpha), space);
    const satisfies = (color: Color) => strength(options)(measure(color, backdrop, algorithm)) >= Math.abs(options.target);
    const search = (extreme: number) =>
        Option.map(Option.liftPredicate(at(extreme), satisfies), (edge) =>
            Array.range(1, 28).reduce(
                (bound) => {
                    const middle = (bound.pass + bound.fail) / 2;
                    const probe = at(middle);
                    return satisfies(probe) ? { ...bound, pass: middle, color: probe } : { ...bound, fail: middle };
                },
                { pass: extreme, fail: start, color: edge },
            ),
        );
    return Option.orElse(Option.liftPredicate(bounded(foreground, space), satisfies), () => {
        const found = Array.getSomes((prefer === undefined ? [EXTREMES.darker, EXTREMES.lighter] : [EXTREMES[prefer]]).map(search));
        return Array.isReadonlyArrayNonEmpty(found)
            ? Option.some(
                  Array.min(
                      found,
                      Order.mapInput(Number.Order, ({ pass }) => Math.abs(pass - start)),
                  ).color,
              )
            : Option.none();
    });
};

const ensure = (foreground: Color, background: Color, options: Target): Color => {
    const { algorithm = 'WCAG21', space = 'srgb', prefer } = options;
    const backdrop = background.withAlpha(1);
    return Option.getOrElse(solve(bounded(Mix.compositeOver(foreground, backdrop), space), backdrop, options), () => {
        const extremes = Record.map(EXTREMES, (lightness) => bounded(Color.of('oklch', [lightness, 0, null]), space));
        return prefer === undefined
            ? Array.max(
                  [extremes.darker, extremes.lighter],
                  Order.mapInput(Number.Order, (color) => strength(options)(measure(color, backdrop, algorithm))),
              )
            : extremes[prefer];
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Contrast = { measure, level, solve, ensure } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Contrast };
