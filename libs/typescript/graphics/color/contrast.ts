import { ColorSpace, contrast as colorJsContrast } from 'colorjs.io/fn';
import { Array as EffectArray, Number as EffectNumber, Option, Order, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';
import { Space } from '#/space';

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

const toPlain = (color: Color) => {
    Space.ensureRegistered();
    return {
        space: ColorSpace.get(color.space),
        coords: [color.coords[0], color.coords[1], color.coords[2]] as [number | null, number | null, number | null],
        alpha: color.alpha,
    };
};

const measure = (foreground: Color, background: Color, algorithm: (typeof Algorithm)['Type'] = 'wcag'): number => {
    const [fg, bg] = (foreground.alpha ?? 1) >= 1 && (background.alpha ?? 1) >= 1 ? ([foreground, background] as const) : ([Mix.blend(background, foreground).withAlpha(1), background.withAlpha(1)] as const);
    return colorJsContrast(toPlain(bg), toPlain(fg), ALGORITHMS[algorithm]);
};

const wcagLevel = (foreground: Color, background: Color, size: (typeof TextSize)['Type'] = 'normal'): (typeof WcagLevel)['Type'] => {
    const ratio = measure(foreground, background, 'wcag');
    const [aa, aaa] = size === 'large' ? [3, 4.5] : [4.5, 7];
    if (ratio >= aaa) {
        return 'AAA';
    }
    return ratio >= aa ? 'AA' : 'fail';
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
    const startL = EffectNumber.clamp(rawL ?? 0.5, { minimum: 0, maximum: 1 });
    const chroma = rawC ?? 0;

    const candidateAt = (l: number) => Gamut.map(Color.of('oklch', [l, chroma, hue], foreground.alpha), { space, method: 'css' });
    const satisfies = (color: Color) => Math.abs(measure(color, background, algorithm)) >= targetMagnitude;

    const initial = candidateAt(startL);
    if (satisfies(initial)) {
        return Option.some(initial);
    }

    const searchBound = (extreme: number): Option.Option<{ readonly l: number; readonly color: Color }> => {
        const edge = candidateAt(extreme);
        if (!satisfies(edge)) {
            return Option.none();
        }
        const state = EffectArray.range(1, 28).reduce<{ readonly pass: number; readonly fail: number; readonly color: Color }>(
            (acc) => {
                const mid = (acc.pass + acc.fail) / 2;
                const probe = candidateAt(mid);
                return satisfies(probe) ? { pass: mid, fail: acc.fail, color: probe } : { pass: acc.pass, fail: mid, color: acc.color };
            },
            { pass: extreme, fail: startL, color: edge },
        );
        return Option.some({ l: state.pass, color: state.color });
    };

    const candidates = EffectArray.getSomes([prefer === 'lighter' ? Option.none() : searchBound(0), prefer === 'darker' ? Option.none() : searchBound(1)]);
    return EffectArray.isReadonlyArrayNonEmpty(candidates)
        ? Option.some(
              EffectArray.min(
                  candidates,
                  Order.mapInput(EffectNumber.Order, ({ l }) => Math.abs(l - startL)),
              ).color,
          )
        : Option.none();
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
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Contrast };
