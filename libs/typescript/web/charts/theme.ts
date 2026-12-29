import { Pattern } from '@rasm/web-effects/pattern';
import { Array, Effect, Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const token = (name: string) => Schema.String.pipe(Schema.withConstructorDefault(Effect.succeed(`var(--color-${name})`)));

const steps = (scale: string, count: number): readonly string[] => Array.makeBy(count, (index) => `var(--color-${scale}-${index + 1}, var(--color-neutral-text))`);

const Paints = Schema.Array(Schema.String);

const ramp = (scale: string, count: number) => Paints.pipe(Schema.withConstructorDefault(Effect.succeed(steps(scale, count))));

// --- [TYPES] ---------------------------------------------------------------------------

class ChartTheme extends Schema.Class<ChartTheme, { readonly brand: unique symbol }>('ChartTheme')({
    foreground: token('neutral-text'),
    muted: token('muted'),
    grid: token('separator'),
    background: token('canvas'),
    categorical: ramp('categorical', 8),
    sequential: ramp('sequential', 4),
    diverging: ramp('diverging', 9),
    dashes: Schema.optionalKey(Paints),
    patterns: Schema.Array(Pattern).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    fade: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])),
    labelAngles: Schema.Array(Schema.Finite).pipe(Schema.withConstructorDefault(Effect.succeed([-45, -90]))),
    labelLines: Schema.Int.pipe(Schema.withConstructorDefault(Effect.succeed(3))),
    labelShare: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1 / 3))),
    dimmedOpacity: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0.25))),
}) {
    static readonly of = ({ categorical, sequential, diverging }: Record.ReadonlyRecord<'categorical' | 'sequential' | 'diverging', readonly unknown[]>, options: Partial<ChartTheme> = {}): ChartTheme =>
        ChartTheme.make({ ...options, ...Record.map({ categorical, sequential, diverging }, ({ length }, scale) => steps(scale, length)) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartTheme };
