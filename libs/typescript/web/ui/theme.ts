import { ColorScheme } from '@rasm/color/scheme';
import { FontFallback } from '@rasm/typography/font/fallback';
import { TypeScale } from '@rasm/typography/scale';
import { Array, Duration, Number, Option, Record, Schema, Struct } from 'effect';
import type { GenericFontFamily } from 'lightningcss';
import { createGeneratorEasing, generateLinearEasing, spring } from 'motion-dom';
import { type ChildProps, parse, root } from 'postcss';
import customMedia from 'postcss-custom-media';
import { calculateSpaceScale } from 'utopia-core';
import type { Plugin } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CASCADE = ['reset', 'tokens', 'base', 'components', 'motion', 'app'] as const;

const STACKING = ['raised', 'sticky'] as const;

const FONTS = ['body', 'heading', 'code'] as const;

const GENERIC = ['serif', 'sans-serif', 'cursive', 'fantasy', 'monospace', 'system-ui', 'emoji', 'math', 'fangsong', 'ui-serif', 'ui-sans-serif', 'ui-monospace', 'ui-rounded'] as const satisfies readonly GenericFontFamily[];

const STYLESHEET_READS = { space: { negative: 3, positive: 1 }, motion: 2, elevation: 3 } as const;

const MODULE = 'virtual:@rasm/web-ui/theme.css';

// --- [MODELS] --------------------------------------------------------------------------

const Ratio = Schema.Finite.check(Schema.isGreaterThan(1));

const Count = (minimum: number) => Schema.Int.check(Schema.isGreaterThanOrEqualTo(minimum));

const Generic = Schema.Literals(GENERIC);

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
    color: ColorScheme,
    type: TypeScale,
    fonts: Schema.Struct(Struct.Record(FONTS, FontStack)),
    space: Space,
    radius: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    motion: Motion,
    elevation: Elevation,
    layers: Layers,
    containers: Containers,
}) {
    // --- [EMISSION]

    toCss(): string {
        const motion = this.#motion();
        const lengths = [...this.#space().map(({ label, clamp }) => ({ prop: `--space-${label}`, value: clamp })), { prop: '--radius', value: `calc(var(--text-0) * ${this.radius})` }, { prop: '--focus-ring', value: '2px' }];
        const times = Record.map(motion, ({ durations }, family) => durations.map((duration, index) => ({ prop: `--duration-${family}-${index + 1}`, value: `${Math.round(Duration.toMillis(duration))}ms` })));
        const declarations = [
            ...lengths,
            ...Record.values(times).flat(),
            ...Record.collect(motion, (family, { easing }) => ({ prop: `--ease-${family}`, value: easing })),
            ...this.type.steps.flatMap(({ step, clamp, leading, tracking }) => [
                { prop: `--text-${step}`, value: clamp },
                { prop: `--leading-${step}`, value: `${leading}` },
                { prop: `--tracking-${step}`, value: `${tracking}em` },
            ]),
            ...Record.collect(this.fonts, (role, stack) => ({ prop: `--font-${role}`, value: Theme.#stack(stack).map(Theme.#family).join(', ') })),
            ...Array.makeBy(this.elevation.levels, (index) => {
                const offset = this.elevation.strength * this.elevation.ratio ** index;
                return { prop: `--shadow-${index + 1}`, value: `0 calc(var(--text-0) * ${offset}) calc(var(--text-0) * ${offset * this.elevation.ratio}) var(--color-shadow)` };
            }),
            ...this.layers.map((name, index) => ({ prop: `--layer-${name}`, value: `${index + 1}` })),
            { prop: '--measure', value: `${this.containers.measure}ch` },
        ];
        const fallbacks = Record.fromIterableWith(Record.values(this.fonts), ({ families, fallback }) => [Array.headNonEmpty(families), Option.fromUndefinedOr(fallback)]);
        return root({
            nodes: [
                { name: 'layer', params: CASCADE.join(', ') },
                ...parse(this.color.toCss({ layer: 'tokens' })).nodes,
                ...lengths.map(register({ syntax: '<length>', initial: '0px' })),
                ...Record.values(times)
                    .flat()
                    .map(register({ syntax: '<time>', initial: '0s' })),
                ...Record.collect(Record.getSomes(fallbacks), (family, { local, sizeAdjust, ascentOverride, descentOverride, lineGapOverride }) => ({
                    name: 'font-face',
                    nodes: [
                        { prop: 'font-family', value: Theme.#family(`${family} fallback`) },
                        { prop: 'src', value: local.map((name) => `local(${quote(name)})`).join(', ') },
                        ...Record.collect({ 'size-adjust': sizeAdjust, 'ascent-override': ascentOverride, 'descent-override': descentOverride, 'line-gap-override': lineGapOverride }, (prop, ratio) => ({ prop, value: `${ratio * 100}%` })),
                    ],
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
        }).toString();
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
            load: { filter: { id: new RegExp(`^${RegExp.escape(resolved)}$`, 'u') }, handler: () => css },
        };
    }

    // --- [DERIVATION]

    #space() {
        const { width, size, relativeTo } = this.type;
        const { ratio, steps, pairs = [] } = this.space;
        const config = {
            minWidth: width.min,
            maxWidth: width.max,
            minSize: size.min,
            maxSize: size.max,
            relativeTo,
            negativeSteps: Array.makeBy(steps.negative, (index) => ratio ** -(index + 1)),
            positiveSteps: Array.makeBy(steps.positive, (index) => ratio ** (index + 1)),
        };
        const { sizes } = calculateSpaceScale(config);
        const scale = calculateSpaceScale({
            ...config,
            customSizes: pairs.flatMap((pair) =>
                Option.toArray(
                    Option.all(
                        pair.map((step) =>
                            Option.map(
                                Array.findFirst(sizes, ({ multiplier }) => multiplier === ratio ** step),
                                Struct.get('label'),
                            ),
                        ),
                    ),
                ).map(Array.join('-')),
            ),
        });
        return [...scale.sizes, ...scale.oneUpPairs, ...scale.customPairs];
    }

    #motion() {
        const { base, ratio, steps, bounce } = this.motion;
        return Record.map({ effects: 0, spatial: bounce }, (oscillation) => {
            const { ease, duration } = createGeneratorEasing({ visualDuration: Duration.toSeconds(base), bounce: oscillation }, undefined, spring);
            const settle = Duration.seconds(duration);
            return { easing: generateLinearEasing(ease, Duration.toMillis(settle)), durations: Array.makeBy(steps, (index) => Duration.times(settle, ratio ** index)) };
        });
    }

    #media(): readonly ChildProps[] {
        return Array.range(2, this.containers.columns).map((columns) => ({ name: 'custom-media', params: `--columns-${columns} (width >= ${columns * this.containers.measure}ch)` }));
    }

    static readonly #stack = ({ families, fallback }: FontStack): readonly string[] =>
        Option.match(Option.fromUndefinedOr(fallback), {
            onNone: () => families,
            onSome: () => [Array.headNonEmpty(families), `${Array.headNonEmpty(families)} fallback`, ...Array.tailNonEmpty(families)],
        });

    static readonly #family = (name: string): string => (Schema.is(Generic)(name) ? name : quote(name));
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
