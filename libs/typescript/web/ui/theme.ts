import { Color } from '@rasm/color/color';
import type { ColorError } from '@rasm/color/errors';
import { Material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { FontFallback } from '@rasm/typography/font/fallback';
import { TypeScale } from '@rasm/typography/scale';
import { Array, Duration, Effect, Function, Match, Number, Option, Record, Result, Schema, String, Struct } from 'effect';
import { createGeneratorEasing, generateLinearEasing, spring } from 'motion-dom';
import { calculateSpaceScale } from 'utopia-core';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CASCADE = ['reset', 'tokens', 'base', 'vendor', 'components', 'motion', 'app'] as const;

const STACKING = ['raised', 'sticky'] as const;

const FONTS = ['body', 'heading', 'code'] as const;

const GENERIC_FAMILIES = new Set(['serif', 'sans-serif', 'cursive', 'fantasy', 'monospace', 'system-ui', 'emoji', 'math', 'fangsong', 'ui-serif', 'ui-sans-serif', 'ui-monospace', 'ui-rounded']);

const STYLESHEET_READS = { space: { negative: 3, positive: 1 }, motion: 2, elevation: 3 } as const;

const LINE_START = /^/gmu;

const QUOTE_ESCAPE = /["\\\n]/gu;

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

const MaterialRule = Schema.Struct({
    backdrops: Schema.NonEmptyArray(Color.FromInput),
    level: Schema.optionalKey(Color.Contrast),
    tintStops: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])),
});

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
    material: Schema.optionalKey(MaterialRule),
}) {
    // --- [CONSTRUCTORS]

    static readonly #default = Function.memoize((self: typeof Theme) => self.make({}));

    static get default(): Theme {
        return Theme.#default(Theme);
    }

    // --- [EMISSION]

    mediaQueries(): readonly string[] {
        return Array.range(2, this.containers.columns).map((columns) => `--columns-${columns} (width >= ${columns * this.containers.measure}ch)`);
    }

    toShadowCss(): Result.Result<string, ColorError> {
        return this.toCss({ selector: ':host, :host > [popover]', properties: false });
    }

    toCss({ selector = ':root', properties = true, layer = 'tokens' }: { readonly selector?: string | undefined; readonly properties?: boolean | undefined; readonly layer?: string | null | undefined } = {}): Result.Result<string, ColorError> {
        const motion = this.#motion();
        const lengths = [...this.#space().map(({ label, clamp }) => ({ prop: `--space-${label}`, value: clamp })), { prop: '--radius', value: `calc(var(--text-0) * ${this.radius})` }, { prop: '--focus-ring', value: '2px' }];
        const times = Record.map(motion, ({ durations }, family) => durations.map((duration, index) => ({ prop: `--duration-${family}-${index + 1}`, value: `${Math.round(Duration.toMillis(duration))}ms` })));
        const timeDeclarations = Record.values(times).flat();
        const fallbacks = Record.fromIterableWith(Record.values(this.fonts), ({ families, fallback }) => [Array.headNonEmpty(families), Option.fromUndefinedOr(fallback)]);
        return Result.map(
            Result.all({
                colorCss: this.color.toCss({ layer: layer ?? undefined, selector, declarations: properties ? 'registered' : 'inline' }),
                glass: this.material === undefined ? Result.succeed(undefined) : Material.glass({ scheme: this.color, backdrops: this.material.backdrops, level: this.material.level, tintStops: this.material.tintStops }),
            }),
            ({ colorCss, glass }) => {
                const glassDeclarations = glass === undefined ? [] : Record.collect(glass.light, (role, lightColor) => ({ prop: `--glass-${String.kebabCase(role)}`, value: `light-dark(${lightColor.toCss()}, ${glass.dark[role].toCss()})` }));
                const declarations = [
                    ...lengths,
                    ...timeDeclarations,
                    ...Record.collect(motion, (family, { easing }) => ({ prop: `--ease-${family}`, value: easing })),
                    ...this.type.steps().flatMap(({ step, clamp, leading, tracking }) => Record.collect({ text: clamp, leading: leading.clamp, tracking: tracking.clamp }, (token, value) => ({ prop: `--${token}-${step}`, value }))),
                    { prop: '--text-box-edge', value: 'cap alphabetic' },
                    ...Record.collect(this.fonts, (role, stack) => ({ prop: `--font-${role}`, value: Theme.#stack(stack).map(Theme.#family).join(', ') })),
                    ...Array.makeBy(this.elevation.levels, (index) => {
                        const offset = this.elevation.strength * this.elevation.ratio ** index;
                        return { prop: `--shadow-${index + 1}`, value: `0 calc(var(--text-0) * ${offset}) calc(var(--text-0) * ${offset * this.elevation.ratio}) var(--color-shadow)` };
                    }),
                    ...this.layers.map((name, index) => ({ prop: `--layer-${name}`, value: `${index + 1}` })),
                    { prop: '--measure', value: `${this.containers.measure}ch` },
                    ...glassDeclarations,
                ];
                const prelude = properties
                    ? [
                          ...lengths.map(register({ syntax: '<length>', initial: '0px' })),
                          ...timeDeclarations.map(register({ syntax: '<time>', initial: '0s' })),
                          ...Record.collect(Record.getSomes(fallbacks), (family, fallback) =>
                              cssBlock('@font-face', [
                                  formatDecl({ prop: 'font-family', value: Theme.#family(`${family} fallback`) }),
                                  formatDecl({ prop: 'src', value: fallback.local.map((name) => `local(${quote(name)})`).join(', ') }),
                                  ...Record.collect(fallback.descriptors(), (prop, value) => formatDecl({ prop, value })),
                              ]),
                          ),
                          ...this.mediaQueries().map((query) => `@custom-media ${query};`),
                      ]
                    : [];
                const tokenRules = [
                    cssBlock(selector, declarations.map(formatDecl)),
                    cssBlock('@media (prefers-reduced-motion: reduce)', [
                        cssBlock(
                            selector,
                            times.spatial.map(({ prop }) => formatDecl({ prop, value: '0s' })),
                        ),
                    ]),
                ];
                const wrapped = layer === null ? tokenRules : [cssBlock(`@layer ${layer}`, tokenRules)];
                return [`@layer ${CASCADE.join(', ')};`, colorCss, ...prelude, ...wrapped].join('\n');
            },
        );
    }

    // --- [DERIVATION]

    #space(): readonly { readonly label: string; readonly clamp: string }[] {
        const { ratio, steps, pairs = [] } = this.space;
        return TypeScale.fields.progression.match(this.type.progression, {
            Static: ({ size }) => {
                const indices = Array.range(-steps.negative, steps.positive);
                const valueAt = (step: number) => `${Number.round((size * ratio ** step) / 16, 4) + 0}rem`;
                return [
                    ...indices.map((step) => ({ label: spaceLabel(step), clamp: valueAt(step) })),
                    ...Array.window(indices, 2).map(([from, to]) => ({ label: `${spaceLabel(from)}-${spaceLabel(to)}`, clamp: valueAt(from) })),
                    ...pairs.map(([from, to]) => ({ label: `${spaceLabel(from)}-${spaceLabel(to)}`, clamp: valueAt(from) })),
                ];
            },
            Fluid: (fluid) => {
                const full = {
                    minWidth: fluid.width.min,
                    maxWidth: fluid.width.max,
                    minSize: fluid.size.min,
                    maxSize: fluid.size.max,
                    ...Struct.pick(fluid, ['relativeTo']),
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
                return [...scale.sizes, ...scale.oneUpPairs, ...scale.customPairs].map(({ label, clamp }) => ({ label, clamp }));
            },
        });
    }

    #motion() {
        const { base, ratio, steps, bounce } = this.motion;
        return Record.map({ effects: 0, spatial: bounce }, (oscillation) => {
            const { ease, duration } = createGeneratorEasing({ visualDuration: Duration.toSeconds(base), bounce: oscillation }, undefined, spring);
            const period = Duration.seconds(duration);
            return { easing: generateLinearEasing(ease, Duration.toMillis(period)), durations: Array.makeBy(steps, (index) => Duration.times(period, ratio ** index)) };
        });
    }

    static readonly #stack = ({ families, fallback }: FontStack): readonly string[] => (fallback === undefined ? families : [Array.headNonEmpty(families), `${Array.headNonEmpty(families)} fallback`, ...Array.tailNonEmpty(families)]);

    static readonly #family = (name: string): string => (GENERIC_FAMILIES.has(name) ? name : quote(name));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const spaceLabel = Match.type<number>().pipe(
    Match.when(0, () => 's'),
    Match.when(-1, () => 'xs'),
    Match.when(Number.isLessThan(-1), (step) => `${-step}xs`),
    Match.when(1, () => 'm'),
    Match.when(2, () => 'l'),
    Match.when(3, () => 'xl'),
    Match.orElse((step) => `${step - 2}xl`),
);

const formatDecl = ({ prop, value }: { readonly prop: string; readonly value: string }): string => `${prop}: ${value};`;

const cssBlock = (header: string, lines: readonly string[]): string => `${header} {\n${lines.map((line) => line.replaceAll(LINE_START, '  ')).join('\n')}\n}`;

const register =
    ({ syntax, initial }: { readonly syntax: string; readonly initial: string }) =>
    ({ prop }: { readonly prop: string }): string =>
        cssBlock(`@property ${prop}`, [`syntax: '${syntax}';`, 'inherits: true;', `initial-value: ${initial};`]);

const quote = (text: string): string => `"${text.replaceAll(QUOTE_ESCAPE, (character) => `\\${character.charCodeAt(0).toString(16)} `)}"`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Theme };
