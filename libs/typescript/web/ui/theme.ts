import { Color } from '@rasm/color/color';
import type { ColorError } from '@rasm/color/errors';
import { Material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { FontFallback } from '@rasm/typography/font/fallback';
import { TypeScale } from '@rasm/typography/scale';
import { Array, Duration, Effect, Function, Number, Option, Record, Result, Schema, String, Struct } from 'effect';
import { createGeneratorEasing, generateLinearEasing, spring } from 'motion-dom';
import { calculateSpaceScale } from 'utopia-core';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STACKING = ['raised', 'sticky'] as const;

const GENERIC_FAMILIES = new Set(['serif', 'sans-serif', 'cursive', 'fantasy', 'monospace', 'system-ui', 'emoji', 'math', 'fangsong', 'ui-serif', 'ui-sans-serif', 'ui-monospace', 'ui-rounded']);

const SPACE_LABELS = ['xs', 's', 'm', 'l', 'xl'] as const;

const ESCAPE_CSS_STRING = /["\\\n\r\f]/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Ratio = Schema.Finite.check(Schema.isGreaterThan(1));

const Count = (minimum: number) => Schema.Int.check(Schema.isGreaterThanOrEqualTo(minimum));

class FontStack extends Schema.Opaque<FontStack>()(Schema.Struct({ families: Schema.NonEmptyArray(Schema.String), fallback: Schema.optionalKey(FontFallback) })) {}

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
    fonts: Schema.Struct({ body: FontStack, heading: FontStack, code: FontStack }).pipe(
        Schema.withConstructorDefault(Effect.succeed({ body: FontStack.make({ families: ['system-ui', 'sans-serif'] }), heading: FontStack.make({ families: ['system-ui', 'sans-serif'] }), code: FontStack.make({ families: ['ui-monospace', 'monospace'] }) })),
    ),
    space: Schema.Struct({ ratio: Ratio, steps: Schema.Struct({ negative: Count(3), positive: Count(1) }), pairs: Schema.Tuple([Schema.Int, Schema.Int]).pipe(Schema.Array, Schema.optionalKey) })
        .check(Schema.makeFilter(({ steps, pairs = [] }) => pairs.flat().every(Number.between({ minimum: -steps.negative, maximum: steps.positive })), { expected: 'pair steps inside the space scale' }))
        .pipe(Schema.withConstructorDefault(Effect.succeed({ ratio: 1.5, steps: { negative: 3, positive: 3 } }))),
    radius: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.withConstructorDefault(Effect.succeed(0.25))),
    focusRing: Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.withConstructorDefault(Effect.succeed(2))),
    textBoxEdge: Schema.NonEmptyString.pipe(Schema.withConstructorDefault(Effect.succeed('cap alphabetic'))),
    motion: Schema.Struct({ base: Schema.Duration, ratio: Ratio, steps: Count(2), bounce: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1, exclusiveMaximum: true })) }).pipe(Schema.withConstructorDefault(Effect.succeed({ base: Duration.millis(100), ratio: 1.5, steps: 2, bounce: 0.2 }))),
    elevation: Schema.Struct({ levels: Count(3), ratio: Ratio, strength: Schema.Finite.check(Schema.isGreaterThan(0)) }).pipe(Schema.withConstructorDefault(Effect.succeed({ levels: 3, ratio: 2, strength: 0.125 }))),
    layers: Schema.NonEmptyArray(Schema.String)
        .check(
            Schema.makeFilter(
                (names) => {
                    const present = new Set(names);
                    return STACKING.every((name) => present.has(name));
                },
                { expected: `stack levels including ${STACKING.join(', ')}` },
            ),
        )
        .pipe(Schema.withConstructorDefault(Effect.succeed([...STACKING]))),
    containers: Schema.Struct({ measure: Count(1), columns: Count(2) }).pipe(Schema.withConstructorDefault(Effect.succeed({ measure: 65, columns: 3 }))),
    material: Schema.optionalKey(
        Schema.Struct({
            backdrops: Schema.NonEmptyArray(Color.FromInput),
            level: Schema.optionalKey(Color.Contrast),
            tintStops: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])),
            saturate: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.withConstructorDefault(Effect.succeed(1.75))),
        }),
    ),
}) {
    static readonly #defaultCss = Function.memoize((self: Theme) => self.#renderCss({ selector: ':root', declarations: 'registered', layer: 'tokens' }));
    static readonly #shadowCss = Function.memoize((self: Theme) => self.#renderCss({ selector: ':host, :host > [popover]', declarations: 'inline', layer: 'tokens' }));
    static readonly #stack = ({ families, fallback }: FontStack): readonly string[] => (fallback === undefined ? families : [Array.headNonEmpty(families), `${Array.headNonEmpty(families)} fallback`, ...Array.tailNonEmpty(families)]);
    static readonly #family = (name: string): string => (GENERIC_FAMILIES.has(name) ? name : quote(name));

    static get default(): Theme {
        return defaultTheme(this);
    }

    mediaQueries(): readonly string[] {
        return Array.range(2, this.containers.columns).map((columns) => `--columns-${columns} (width >= ${columns * this.containers.measure}ch)`);
    }

    toShadowCss(): Result.Result<string, ColorError> {
        return Theme.#shadowCss(this);
    }

    toCss({ selector = ':root', declarations = 'registered', layer = 'tokens' }: { readonly selector?: string | undefined; readonly declarations?: 'registered' | 'inline' | undefined; readonly layer?: string | null | undefined } = {}): Result.Result<string, ColorError> {
        return selector === ':root' && declarations === 'registered' && layer === 'tokens' ? Theme.#defaultCss(this) : this.#renderCss({ selector, declarations, layer });
    }

    #renderCss({ selector, declarations, layer }: { readonly selector: string; readonly declarations: 'registered' | 'inline'; readonly layer: string | null }): Result.Result<string, ColorError> {
        const motion = this.#motion();
        const lengths = [...this.#space().map(({ label, clamp }) => ({ prop: `--space-${label}`, value: clamp })), { prop: '--radius', value: `calc(var(--text-0) * ${this.radius})` }, { prop: '--focus-ring', value: `${this.focusRing}px` }];
        const times = Record.map(motion, ({ durations }, family) => durations.map((duration, index) => ({ prop: `--duration-${family}-${index + 1}`, value: `${Math.round(Duration.toMillis(duration))}ms` })));
        const timeDecls = Record.values(times).flat();
        const colorCss = this.color.toCss({ layer: layer ?? undefined, selector, declarations });
        const { material } = this;
        const glass = material === undefined ? Result.succeed(undefined) : Result.map(Material.glass({ scheme: this.color, backdrops: material.backdrops, level: material.level, tintStops: material.tintStops }), (resolved) => ({ ...resolved, saturate: material.saturate }));
        return Result.map(Result.all({ colorCss, glass }), ({ colorCss: colors, glass: mat }) => {
            const tokens = [
                ...lengths,
                ...timeDecls,
                ...Record.collect(motion, (family, { easing }) => ({ prop: `--ease-${family}`, value: easing })),
                ...this.type.steps().flatMap(({ step, clamp, leading, tracking }) => Record.collect({ text: clamp, leading: leading.clamp, tracking: tracking.clamp }, (token, value) => ({ prop: `--${token}-${step}`, value }))),
                { prop: '--text-box-edge', value: this.textBoxEdge },
                ...Record.collect(this.fonts, (role, stack) => ({ prop: `--font-${role}`, value: Theme.#stack(stack).map(Theme.#family).join(', ') })),
                ...Array.makeBy(this.elevation.levels, (index) => {
                    const offset = this.elevation.strength * this.elevation.ratio ** index;
                    const blur = offset * this.elevation.ratio;
                    return { prop: `--shadow-${index + 1}`, value: `0 calc(var(--text-0) * ${offset}) calc(var(--text-0) * ${blur}) var(--color-shadow-key), 0 0 calc(var(--text-0) * ${blur * 2}) var(--color-shadow-ambient)` };
                }),
                ...this.layers.map((name, index) => ({ prop: `--layer-${name}`, value: `${index + 1}` })),
                { prop: '--measure', value: `${this.containers.measure}ch` },
                ...(mat === undefined ? [] : [...Record.collect(mat.light, (role, light) => ({ prop: `--glass-${String.kebabCase(role)}`, value: `light-dark(${light.toCss()}, ${mat.dark[role].toCss()})` })), { prop: '--glass-saturate', value: `${mat.saturate}` }]),
            ];
            const fallbacks = Record.getSomes(Record.fromIterableWith(Record.values(this.fonts), ({ families, fallback }) => [Array.headNonEmpty(families), Option.fromUndefinedOr(fallback)]));
            const prelude =
                declarations === 'registered'
                    ? [
                          ...lengths.map(register('<length>', '0px')),
                          ...timeDecls.map(register('<time>', '0s')),
                          ...Record.collect(fallbacks, (family, fb) =>
                              cssBlock('@font-face', [formatDecl({ prop: 'font-family', value: Theme.#family(`${family} fallback`) }), formatDecl({ prop: 'src', value: fb.local.map((n) => `local(${quote(n)})`).join(', ') }), ...Record.collect(fb.descriptors(), (prop, value) => formatDecl({ prop, value }))]),
                          ),
                          ...this.mediaQueries().map((query) => `@custom-media ${query};`),
                      ]
                    : [];
            const reduced = times.spatial.map(({ prop }) => formatDecl({ prop, value: '0s' }));
            const tokenRules = [cssBlock(selector, tokens.map(formatDecl)), cssBlock('@media (prefers-reduced-motion: reduce)', [cssBlock(selector, reduced)])];
            return [...(layer === null ? [] : ['@layer reset, tokens, base, vendor, components, motion, app;']), colors, ...prelude, ...(layer === null ? tokenRules : [cssBlock(`@layer ${layer}`, tokenRules)])].join('\n');
        });
    }

    #space(): readonly { readonly label: string; readonly clamp: string }[] {
        const { ratio, steps, pairs = [] } = this.space;
        return TypeScale.fields.progression.match(this.type.progression, {
            Static: ({ size }) => {
                const indices = Array.range(-steps.negative, steps.positive);
                const at = (step: number) => `${Number.round((size * ratio ** step) / 16, 4) + 0}rem`;
                const pair = ([from, to]: readonly [number, number]) => ({ label: `${spaceLabel(from)}-${spaceLabel(to)}`, clamp: at(from) });
                return [...indices.map((step) => ({ label: spaceLabel(step), clamp: at(step) })), ...Array.window(indices, 2).map(pair), ...pairs.map(pair)];
            },
            Fluid: (fluid) => {
                const scale = calculateSpaceScale({
                    minWidth: fluid.width.min,
                    maxWidth: fluid.width.max,
                    minSize: fluid.size.min,
                    maxSize: fluid.size.max,
                    ...Struct.pick(fluid, ['relativeTo']),
                    negativeSteps: Array.makeBy(steps.negative, (i) => ratio ** -(i + 1)),
                    positiveSteps: Array.makeBy(steps.positive, (i) => ratio ** (i + 1)),
                    ...(Array.isReadonlyArrayEmpty(pairs) ? {} : { customSizes: pairs.map(([from, to]) => `${spaceLabel(from)}-${spaceLabel(to)}`) }),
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const defaultTheme = Function.memoize((ctor: typeof Theme) => ctor.make({}));

const spaceLabel = (step: number): string => SPACE_LABELS[step + 1] ?? (step < -1 ? `${-step}xs` : `${step - 2}xl`);

const formatDecl = ({ prop, value }: { readonly prop: string; readonly value: string }): string => `${prop}: ${value};`;

const cssBlock = (header: string, lines: readonly string[]): string => `${header} {\n${lines.map((line) => line.replaceAll(/^/gmu, '  ')).join('\n')}\n}`;

const register =
    (syntax: string, initial: string) =>
    ({ prop }: { readonly prop: string }): string =>
        cssBlock(`@property ${prop}`, [`syntax: '${syntax}';`, 'inherits: true;', `initial-value: ${initial};`]);

const quote = (text: string): string => `"${text.replaceAll(ESCAPE_CSS_STRING, (character) => `\\${character.charCodeAt(0).toString(16)} `)}"`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Theme };
