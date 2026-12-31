import { Duration, Effect, Function, Record, Schema, Struct } from 'effect';
import { millisecondsToSeconds } from 'motion-utils';
import { MotionToken } from '#/token';
import { Transition } from '#/transition';

// --- [TYPES] ---------------------------------------------------------------------------

const springs = ({ visualDuration, ratio, bounce }: { readonly visualDuration: Duration.Input; readonly ratio: number; readonly bounce: number }) => {
    const duration = Duration.fromInputUnsafe(visualDuration);
    return Record.map(MotionToken.scale, ({ hasTravel, step }) => Transition.spring(Duration.times(duration, ratio ** step), hasTravel ? bounce : 0));
};

class MotionScheme extends Schema.Class<MotionScheme, { readonly brand: unique symbol }>('MotionScheme')({
    transitions: Schema.Struct(Record.map(springs({ visualDuration: '150 millis', ratio: 1.5, bounce: 0.2 }), (transition) => Transition.pipe(Schema.withConstructorDefault(Effect.succeed(transition))))),
    stagger: Schema.Duration.pipe(Schema.withConstructorDefault(Effect.succeed(Duration.millis(40)))),
    cycle: Schema.Duration.pipe(Schema.withConstructorDefault(Effect.succeed(Duration.seconds(4)))),
}) {
    static readonly of = (options: ({ readonly transition: Transition } | Parameters<typeof springs>[0]) & Partial<Pick<MotionScheme, 'stagger' | 'cycle'>>): MotionScheme =>
        MotionScheme.make({ ...Struct.pick(options, ['stagger', 'cycle']), transitions: 'transition' in options ? Struct.Record(MotionToken.literals, options.transition) : springs(options) });

    static get default(): MotionScheme {
        return MotionScheme.make({ transitions: {} });
    }

    toCss({ selector = ':root', declarations = 'registered', layer = 'tokens' }: { readonly selector?: string | undefined; readonly declarations?: 'registered' | 'unregistered' | undefined; readonly layer?: string | null | undefined } = {}): string {
        const timing = Function.memoize((transition: Transition) => transition.timing());
        const tokens = MotionToken.literals.map((token) => ({ name: `--motion-${token}`, hasTravel: MotionToken.scale[token].hasTravel, ...timing(this.transitions[token]) }));
        const zeroDurations = (names: typeof tokens) => names.map(({ name }) => [`${name}-duration`, '0s'] as const);
        const disabled = zeroDurations(tokens);
        const still = [
            ['--motion-travel', '0'],
            ['--motion-stagger', '0s'],
            ['--motion-ambient', 'paused'],
            ['--motion-scroll', 'auto'],
        ] as const;
        const reduced = [...zeroDurations(tokens.filter(({ hasTravel }) => hasTravel)), ...still];
        const rules = [
            formatRule(selector, [
                ...tokens.flatMap(({ name, duration, easing }) => Record.toEntries({ [`${name}-duration`]: `${millisecondsToSeconds(duration)}s`, [`${name}-easing`]: easing })),
                ['--motion-travel', '1'],
                ['--motion-stagger', `${Duration.toSeconds(this.stagger)}s`],
                ['--motion-cycle', `${Duration.toSeconds(this.cycle)}s`],
                ['--motion-ambient', 'running'],
                ['--motion-scroll', 'smooth'],
            ]),
            `@media (prefers-reduced-motion: reduce) { ${formatRule(selector, reduced)} }`,
            formatRule("[data-motion='reduced']", reduced),
            formatRule("[data-motion='disabled']", [...disabled, ...still]),
            formatRule(
                `${selector}, [data-motion]`,
                tokens.map(({ name }) => [name, `var(${name}-duration) var(${name}-easing)`]),
            ),
        ].join('\n');
        const registered = Record.collect(Record.fromEntries([...disabled, ['--motion-stagger', '0s'], ['--motion-cycle', '4s'], ['--motion-travel', '1']]), (name, initial) =>
            formatRule(`@property ${name}`, [
                ['syntax', initial.endsWith('s') ? "'<time>'" : "'<number>'"],
                ['inherits', 'true'],
                ['initial-value', initial],
            ]),
        );
        return [...(declarations === 'registered' ? registered : []), layer === null ? rules : `@layer ${layer} {\n${rules}\n}`].join('\n');
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatRule = (header: string, declarations: readonly (readonly [name: string, value: string])[]) => `${header} { ${declarations.map(([name, value]) => `${name}: ${value};`).join(' ')} }`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MotionScheme };
