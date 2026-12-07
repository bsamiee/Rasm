import * as ColorJs from 'colorjs.io/fn';
import { Array, Boolean, Match, Number, Option, Order, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';
import { Plain } from '#/plain';
import type { Space } from '#/space';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALGORITHMS = {
    wcag: 'WCAG21',
    apca: 'APCA',
    michelson: 'Michelson',
    weber: 'Weber',
    lstar: 'Lstar',
    'delta-phi': 'DeltaPhi',
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Algorithm = Schema.Literals(Struct.keys(ALGORITHMS));
const WcagLevel = Schema.Literals(['AAA', 'AA', 'fail']);
const TextSize = Schema.Literals(['normal', 'large']);
const Direction = Schema.Literals(['auto', 'lighter', 'darker']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const measure = (foreground: Color, background: Color, algorithm: (typeof Algorithm)['Type'] = 'wcag'): number => {
    const fg = Mix.compositeOver(foreground, background);
    const bg = background.withAlpha(1);
    return ColorJs.contrast(Plain.toPlain(bg), Plain.toPlain(fg), ALGORITHMS[algorithm]);
};

const wcagLevel = (foreground: Color, background: Color, size: (typeof TextSize)['Type'] = 'normal'): (typeof WcagLevel)['Type'] => {
    const ratio = measure(foreground, background, 'wcag');
    const [aa, aaa] = size === 'large' ? [3, 4.5] : [4.5, 7];
    return Match.value(ratio).pipe(
        Match.when(
            (value) => value >= aaa,
            () => 'AAA' as const,
        ),
        Match.when(
            (value) => value >= aa,
            () => 'AA' as const,
        ),
        Match.orElse(() => 'fail' as const),
    );
};

const solve = (
    foreground: Color,
    background: Color,
    options: {
        readonly target: number;
        readonly algorithm?: 'wcag' | 'apca';
        readonly space?: (typeof Space.Id)['Type'];
        readonly prefer?: (typeof Direction)['Type'];
    },
): Option.Option<Color> => {
    const algorithm = options.algorithm ?? 'wcag';
    const space = options.space ?? 'srgb';
    const prefer = options.prefer ?? 'auto';
    const targetMagnitude = Math.abs(options.target);
    const [rawL, rawC, hue] = foreground.to('oklch').coords;
    const startL = Number.clamp(rawL ?? 0.5, { minimum: 0, maximum: 1 });
    const chroma = rawC ?? 0;

    const candidateAt = (l: number) => Gamut.map(Color.of('oklch', [l, chroma, hue], foreground.alpha), { space, method: 'css' });
    const satisfies = (color: Color) => Math.abs(measure(color, background, algorithm)) >= targetMagnitude;
    const searchBound = (extreme: number): Option.Option<{ readonly l: number; readonly color: Color }> => {
        const edge = candidateAt(extreme);
        return Boolean.match(satisfies(edge), {
            onFalse: Option.none,
            onTrue: () => {
                const state = Array.range(1, 28).reduce<{ readonly pass: number; readonly fail: number; readonly color: Color }>(
                    (acc) => {
                        const mid = (acc.pass + acc.fail) / 2;
                        const probe = candidateAt(mid);
                        return satisfies(probe) ? { pass: mid, fail: acc.fail, color: probe } : { pass: acc.pass, fail: mid, color: acc.color };
                    },
                    { pass: extreme, fail: startL, color: edge },
                );
                return Option.some({ l: state.pass, color: state.color });
            },
        });
    };

    const initial = candidateAt(startL);
    return Boolean.match(satisfies(initial), {
        onTrue: () => Option.some(initial),
        onFalse: () => {
            const candidates = Array.getSomes([prefer === 'lighter' ? Option.none() : searchBound(0), prefer === 'darker' ? Option.none() : searchBound(1)]);
            return Array.isReadonlyArrayNonEmpty(candidates)
                ? Option.some(
                      Array.min(
                          candidates,
                          Order.mapInput(Number.Order, ({ l }) => Math.abs(l - startL)),
                      ).color,
                  )
                : Option.none();
        },
    });
};

const pickBestExtreme = (background: Color, algorithm: 'wcag' | 'apca', space: (typeof Space.Id)['Type']): Color => {
    const black = Gamut.map(Color.of('oklch', [0, 0, null]), { space, method: 'css' });
    const white = Gamut.map(Color.of('oklch', [1, 0, null]), { space, method: 'css' });
    return Math.abs(measure(black, background, algorithm)) >= Math.abs(measure(white, background, algorithm)) ? black : white;
};

const ensure = (
    foreground: Color,
    background: Color,
    options: {
        readonly target: number;
        readonly algorithm?: 'wcag' | 'apca';
        readonly space?: (typeof Space.Id)['Type'];
        readonly prefer?: (typeof Direction)['Type'];
        readonly fallback?: 'keep' | 'extreme';
    },
): Color => {
    const algorithm = options.algorithm ?? 'wcag';
    const space = options.space ?? 'srgb';
    const mapped = Gamut.map(Mix.compositeOver(foreground, background), { space, method: 'css' });
    return Boolean.match(Math.abs(measure(mapped, background, algorithm)) >= Math.abs(options.target), {
        onTrue: () => mapped,
        onFalse: () => Option.getOrElse(solve(mapped, background, { target: options.target, algorithm, space, ...(options.prefer === undefined ? {} : { prefer: options.prefer }) }), () => (options.fallback === 'extreme' ? pickBestExtreme(background, algorithm, space) : mapped)),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Contrast = {
    Algorithm,
    WcagLevel,
    TextSize,
    Direction,
    measure,
    wcagLevel,
    solve,
    ensure,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Contrast };
