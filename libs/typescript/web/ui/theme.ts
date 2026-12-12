import type { ColorError } from '@rasm/color/errors';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { FontFallback } from '@rasm/typography/font/fallback';
import { TypeScale } from '@rasm/typography/scale';
import { Array, Duration, Effect, Function, Number, Option, Record, Result, Schema, Struct } from 'effect';
import { createGeneratorEasing, generateLinearEasing, spring } from 'motion-dom';
import { type ChildProps, parse, root } from 'postcss';
import customMedia from 'postcss-custom-media';
import { calculateSpaceScale } from 'utopia-core';
import type { Plugin } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CASCADE = ['reset', 'tokens', 'base', 'vendor', 'components', 'motion', 'app'] as const;

const STACKING = ['raised', 'sticky'] as const;

const FONTS = ['body', 'heading', 'code'] as const;

const GENERIC_FAMILIES = new Set(['serif', 'sans-serif', 'cursive', 'fantasy', 'monospace', 'system-ui', 'emoji', 'math', 'fangsong', 'ui-serif', 'ui-sans-serif', 'ui-monospace', 'ui-rounded']);

const STYLESHEET_READS = { space: { negative: 3, positive: 1 }, motion: 2, elevation: 3 } as const;

const MODULE = 'virtual:@rasm/web-ui/theme.css';

// --- [MODELS] --------------------------------------------------------------------------

const Ratio = Schema.Finite.check(Schema.isGreaterThan(1));

const Count = (minimum: number) => Schema.Int.check(Schema.isGreaterThanOrEqualTo(minimum));

const Space = Schema.Struct({
    ratio: Ratio,
    steps: Schema.Struct({ negative: Count(STYLESHEET_READS.space.negative), positive: Count(STYLESHEET_READS.space.positive) }),
    pairs: Schema.Tuple([Schema.Int, Schema.Int]).pipe(Schema.Array, Schema.optionalKey),
}).check(Schema.makeFilter(({ steps, pairs = [] }) => pairs.flat().every(Number.between({ minimum: -steps.negative, maximum: steps.positive })), { expected: 'pair steps inside the space scale' }));

const Motion = Schema.Struct({
    base: Schema.Duration,
    ratio: Ratio,
    steps: Count(STYLESHEET_READS.motion),
    bounce: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1, exclusiveMaximum: true })),
});

const Elevation = Schema.Struct({ levels: Count(STYLESHEET_READS.elevation), ratio: Ratio, strength: Schema.Finite.check(Schema.isGreaterThan(0)) });

const Containers = Schema.Struct({ measure: Count(1), columns: Count(2) });

class FontStack extends Schema.Opaque<FontStack>()(Schema.Struct({ families: Schema.NonEmptyArray(Schema.String), fallback: Schema.optionalKey(FontFallback) })) {}

const Layers = Schema.NonEmptyArray(Schema.String).check(Schema.makeFilter((names) => new Set(names).isSupersetOf(new Set(STACKING)), { expected: `stack levels including ${STACKING.join(', ')}` }));

class Theme extends Schema.Class<Theme, { readonly brand: unique symbol }>('Theme')({
    color: ColorScheme.pipe(Schema.withConstructorDefault(Effect.sync(() => ColorScheme.default))),
    type: TypeScale.pipe(
        Schema.withConstructorDefault(
            Effect.sync(() =>
                TypeScale.make({
                    progression: { _tag: 'Fluid', width: { min: 320, max: 1440 }, size: { min: 16, max: 18 }, ratio: { min: 1.2, max: 1.25 }, relativeTo: 'viewport-width' },
                    range: { negative: 2, positive: 5 },
                    leading: [
                        { size: 11, ratio: 1.5 },
                        { size: 55, ratio: 1.1 },
                    ],
                    tracking: [
                        { size: 11, em: 0 },
                        { size: 55, em: -0.02 },
                    ],
                }),
            ),
        ),
    ),
    fonts: Schema.Struct(Struct.Record(FONTS, FontStack)).pipe(
        Schema.withConstructorDefault(
            Effect.succeed({
                body: FontStack.make({ families: ['system-ui', 'sans-serif'] }),
                heading: FontStack.make({ families: ['system-ui', 'sans-serif'] }),
                code: FontStack.make({ families: ['ui-monospace', 'monospace'] }),
            }),
        ),
    ),
    space: Space.pipe(Schema.withConstructorDefault(Effect.succeed({ ratio: 1.5, steps: { negative: STYLESHEET_READS.space.negative, positive: 3 } }))),
    radius: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.withConstructorDefault(Effect.succeed(0.25))),
    motion: Motion.pipe(Schema.withConstructorDefault(Effect.succeed({ base: Duration.millis(100), ratio: 1.5, steps: STYLESHEET_READS.motion, bounce: 0.2 }))),
    elevation: Elevation.pipe(Schema.withConstructorDefault(Effect.succeed({ levels: STYLESHEET_READS.elevation, ratio: 2, strength: 0.125 }))),
    layers: Layers.pipe(Schema.withConstructorDefault(Effect.succeed([...STACKING]))),
    containers: Containers.pipe(Schema.withConstructorDefault(Effect.succeed({ measure: 65, columns: 3 }))),
}) {
    // --- [CONSTRUCTORS]

    static readonly #default = Function.memoize((self: typeof Theme) => self.make({}));

    static get default(): Theme {
        return Theme.#default(Theme);
    }

    // --- [EMISSION]

    toCss(): Result.Result<string, ColorError> {
        const motion = this.#motion();
        const lengths = [...this.#space().map(({ label, clamp }) => ({ prop: `--space-${label}`, value: clamp })), { prop: '--radius', value: `calc(var(--text-0) * ${this.radius})` }, { prop: '--focus-ring', value: '2px' }];
        const times = Record.map(motion, ({ durations }, family) => durations.map((duration, index) => ({ prop: `--duration-${family}-${index + 1}`, value: `${Math.round(Duration.toMillis(duration))}ms` })));
        const timeDeclarations = Record.values(times).flat();
        const declarations = [
            ...lengths,
            ...timeDeclarations,
            ...Record.collect(motion, (family, { easing }) => ({ prop: `--ease-${family}`, value: easing })),
            ...this.type.steps().flatMap(({ step, clamp, leading, tracking }) => Record.collect({ text: clamp, leading: leading.clamp, tracking: tracking.clamp }, (token, value) => ({ prop: `--${token}-${step}`, value }))),
            ...Record.collect(this.fonts, (role, stack) => ({ prop: `--font-${role}`, value: Theme.#stack(stack).map(Theme.#family).join(', ') })),
            ...Array.makeBy(this.elevation.levels, (index) => {
                const offset = this.elevation.strength * this.elevation.ratio ** index;
                return { prop: `--shadow-${index + 1}`, value: `0 calc(var(--text-0) * ${offset}) calc(var(--text-0) * ${offset * this.elevation.ratio}) var(--color-shadow)` };
            }),
            ...this.layers.map((name, index) => ({ prop: `--layer-${name}`, value: `${index + 1}` })),
            { prop: '--measure', value: `${this.containers.measure}ch` },
        ];
        const fallbacks = Record.fromIterableWith(Record.values(this.fonts), ({ families, fallback }) => [Array.headNonEmpty(families), Option.fromUndefinedOr(fallback)]);
        return Result.map(this.color.toCss({ layer: 'tokens' }), (tokens) =>
            root({
                nodes: [
                    { name: 'layer', params: CASCADE.join(', ') },
                    ...parse(tokens).nodes,
                    ...lengths.map(register({ syntax: '<length>', initial: '0px' })),
                    ...timeDeclarations.map(register({ syntax: '<time>', initial: '0s' })),
                    ...Record.collect(Record.getSomes(fallbacks), (family, fallback) => ({
                        name: 'font-face',
                        nodes: [{ prop: 'font-family', value: Theme.#family(`${family} fallback`) }, { prop: 'src', value: fallback.local.map((name) => `local(${quote(name)})`).join(', ') }, ...Record.collect(fallback.descriptors(), (prop, value) => ({ prop, value }))],
                    })),
                    ...this.#media(),
                    {
                        name: 'layer',
                        params: 'tokens',
                        nodes: [
                            { selector: ':root', raws: { semicolon: true }, nodes: declarations },
                            { name: 'media', params: '(prefers-reduced-motion: reduce)', nodes: [{ selector: ':root', raws: { semicolon: true }, nodes: times.spatial.map(({ prop }) => ({ prop, value: '0s' })) }] },
                        ],
                    },
                ],
            }).toString(),
        );
    }

    plugin(): Plugin {
        const css = this.toCss();
        const resolved = `\0${MODULE}`;
        return {
            name: '@rasm/web-ui/theme',
            config: () => ({
                css: {
                    postcss: {
                        plugins: [
                            {
                                postcssPlugin: '@rasm/web-ui/theme',
                                Once: (sheet) => {
                                    sheet.prepend(...this.#media());
                                },
                            },
                            customMedia(),
                        ],
                    },
                },
            }),
            resolveId: { filter: { id: new RegExp(`^${RegExp.escape(MODULE)}$`, 'u') }, handler: () => resolved },
            load: { filter: { id: new RegExp(`^${RegExp.escape(resolved)}$`, 'u') }, handler: () => Result.getOrThrow(css) },
        };
    }

    // --- [DERIVATION]

    #space() {
        const { ratio, steps, pairs = [] } = this.space;
        const { config, format } = TypeScale.fields.progression.match(this.type.progression, {
            Static: ({ size }) => ({
                config: { minWidth: 320, maxWidth: 1280, minSize: size, maxSize: size },
                format: ({ label, minSize }: { readonly label: string; readonly minSize: number }) => ({ label, clamp: `${Number.round(minSize / 16, 4) + 0}rem` }),
            }),
            Fluid: (fluid) => ({
                config: { minWidth: fluid.width.min, maxWidth: fluid.width.max, minSize: fluid.size.min, maxSize: fluid.size.max, ...Struct.pick(fluid, ['relativeTo']) },
                format: ({ label, clamp }: { readonly label: string; readonly clamp: string }) => ({ label, clamp }),
            }),
        });
        const full = {
            ...config,
            negativeSteps: Array.makeBy(steps.negative, (index) => ratio ** -(index + 1)),
            positiveSteps: Array.makeBy(steps.positive, (index) => ratio ** (index + 1)),
        };
        const first = calculateSpaceScale(full);
        const scale = Array.isReadonlyArrayEmpty(pairs)
            ? first
            : calculateSpaceScale({
                  ...full,
                  customSizes: pairs.flatMap(([from, to]) => Option.all([Option.fromUndefinedOr(first.sizes[from + steps.negative]?.label), Option.fromUndefinedOr(first.sizes[to + steps.negative]?.label)]).pipe(Option.map(Array.join('-')), Option.toArray)),
              });
        return [...scale.sizes, ...scale.oneUpPairs, ...scale.customPairs].map(format);
    }

    #motion() {
        const { base, ratio, steps, bounce } = this.motion;
        return Record.map({ effects: 0, spatial: bounce }, (oscillation) => {
            const { ease, duration } = createGeneratorEasing({ visualDuration: Duration.toSeconds(base), bounce: oscillation }, undefined, spring);
            const period = Duration.seconds(duration);
            return { easing: generateLinearEasing(ease, Duration.toMillis(period)), durations: Array.makeBy(steps, (index) => Duration.times(period, ratio ** index)) };
        });
    }

    #media(): readonly ChildProps[] {
        return Array.range(2, this.containers.columns).map((columns) => ({ name: 'custom-media', params: `--columns-${columns} (width >= ${columns * this.containers.measure}ch)` }));
    }

    static readonly #stack = ({ families, fallback }: FontStack): readonly string[] => (fallback === undefined ? families : [Array.headNonEmpty(families), `${Array.headNonEmpty(families)} fallback`, ...Array.tailNonEmpty(families)]);

    static readonly #family = (name: string): string => (GENERIC_FAMILIES.has(name) ? name : quote(name));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const register =
    ({ syntax, initial }: { readonly syntax: string; readonly initial: string }) =>
    ({ prop }: { readonly prop: string }) => ({
        name: 'property',
        params: prop,
        raws: { semicolon: true },
        nodes: [
            { prop: 'syntax', value: `'${syntax}'` },
            { prop: 'inherits', value: 'true' },
            { prop: 'initial-value', value: initial },
        ],
    });

const quote = (text: string): string => `"${text.replaceAll(/["\\\n]/gu, (character) => `\\${character.charCodeAt(0).toString(16)} `)}"`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Theme };
