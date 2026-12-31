import { Color } from '@rasm/color/color';
import type { ColorError } from '@rasm/color/errors';
import { material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { FontFallback } from '@rasm/typesetting/font/fallback';
import { TypeScale } from '@rasm/typesetting/type-scale';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Array, Effect, Function, Number, Predicate, Record, Result, Schema, Struct } from 'effect';
import { calculateSpaceScale } from 'utopia-core';

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Length = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

const Ratio = Schema.Finite.check(Schema.isGreaterThan(1));

const Name = Schema.String.check(Schema.isPattern(/^[0-9A-Za-z][\w\-]*$/v, { expected: 'a name CSS takes in an attribute' }));

const Token = Schema.Union([ColorScheme.ToneRole, ColorScheme.Token]);

const FontStack = Schema.Struct({ families: Schema.NonEmptyArray(Schema.String), fallback: Schema.optionalKey(Schema.toType(FontFallback)) });

const Size = Schema.Struct({ text: Schema.Int, height: Positive, ...Struct.Record(['block', 'inline', 'gap'], Length) });

const Density = Schema.Struct({ control: Schema.Finite, space: Positive });

const Shadow = Schema.Struct({ x: Schema.optionalKey(Schema.Finite), y: Schema.Finite, blur: Length, spread: Schema.optionalKey(Schema.Finite), color: ColorScheme.Token });

const channels = { text: 'text', background: 'background', hover: 'background-hover', pressed: 'background-pressed', border: 'border' } as const;

const Paint = Schema.Struct({
    ...Struct.Record(Struct.keys(channels), Schema.optionalKey(Token)),
    edge: Schema.optionalKey(Schema.Literals(['block-start', 'block-end', 'inline-start', 'inline-end'])),
    elevation: Schema.optionalKey(Name),
    underline: Schema.optionalKey(Schema.Boolean),
    material: Schema.optionalKey(Schema.Boolean),
});

const TextRole = Schema.Struct({ step: Schema.Int, font: Schema.Literals(['body', 'heading', 'code']), weight: Schema.optionalKey(Positive), color: Schema.optionalKey(Token), case: Schema.optionalKey(Schema.Literals(['uppercase', 'lowercase', 'capitalize'])), tracking: Schema.optionalKey(Schema.Finite) });

const Part = Schema.Record(Name, Schema.Union([Name, Schema.Array(Name)]));

// --- [VALUES] --------------------------------------------------------------------------

const base = {
    sizes: { xs: { text: -1, height: 1.5, block: 0.125, inline: 0.5, gap: 0.25 }, s: { text: -1, height: 1.875, block: 0.25, inline: 0.625, gap: 0.25 }, m: { text: 0, height: 2.25, block: 0.375, inline: 0.875, gap: 0.5 }, l: { text: 1, height: 2.75, block: 0.5, inline: 1.125, gap: 0.5 } },
    densities: { compact: { control: -0.25, space: 0.75 }, regular: { control: 0, space: 1 }, comfortable: { control: 0.25, space: 1.25 } },
    variants: {
        plain: {},
        solid: { text: 'on-fill', background: 'fill', hover: 'fill-hover', pressed: 'fill-pressed' },
        soft: { text: 'text', background: 'tint', hover: 'tint-hover', pressed: 'tint-pressed' },
        outline: { text: 'text', hover: 'tint', pressed: 'tint-hover', border: 'border' },
        ghost: { text: 'text', hover: 'tint', pressed: 'tint-hover' },
        link: { text: 'text', underline: true },
        inset: { background: 'canvas', border: 'separator-strong' },
        panel: { background: 'panel', border: 'separator' },
        elevated: { background: 'elevated', border: 'separator', elevation: 'overlay' },
        glass: { material: true, elevation: 'overlay' },
    },
    text: {
        display: { step: 5, font: 'heading' },
        heading: { step: 3, font: 'heading' },
        subheading: { step: 1, font: 'heading', weight: 600 },
        title: { step: 0, font: 'heading', weight: 600 },
        label: { step: 0, font: 'body', weight: 500 },
        description: { step: -1, font: 'body', color: 'muted' },
        error: { step: -1, font: 'body', color: 'danger-text' },
        code: { step: -1, font: 'code' },
    },
    parts: {
        'CommandPalette-progress': { tone: 'accent' },
        'CommandPalette-breadcrumb': { size: 'xs', variant: 'soft' },
        'CommandPalette-selectButton': { size: 's', variant: 'ghost' },
        'CommandPalette-actionsButton': { size: 's', variant: 'ghost' },
        affix: { variant: 'inset' },
        avatar: { shape: ['person', 'entity'] },
        avatars: { topmost: ['first', 'last'] },
        badge: { variant: 'soft', size: 'xs', shape: ['dot'] },
        button: { variant: 'outline', shape: ['square'] },
        card: { variant: 'panel', axis: ['block', 'inline'] },
        disclosure: {},
        facts: {},
        group: { axis: ['inline', 'block'] },
        icon: {},
        inputGroup: { variant: 'inset' },
        item: {},
        page: { fill: ['viewport'] },
        popup: { variant: 'elevated' },
        prose: {},
        scrim: { side: ['top', 'bottom', 'radial'] },
        scroller: {},
        separator: {},
        shortcut: {},
        skeleton: {},
        stack: { axis: ['block', 'inline'], align: ['start', 'center', 'end', 'stretch', 'baseline'], justify: ['start', 'center', 'end', 'between'], wrap: ['wrap', 'nowrap'], gap: ['none', '3xs', '2xs', 'xs', 's', 'm', 'l', 'xl', '2xl'] },
        table: { size: 's' },
        tabs: { presentation: ['tray', 'line'], height: ['current', 'longest'] },
    },
} as const satisfies {
    readonly sizes: Record.ReadonlyRecord<string, typeof Size.Type>;
    readonly densities: Record.ReadonlyRecord<string, typeof Density.Type>;
    readonly variants: Record.ReadonlyRecord<string, typeof Paint.Type>;
    readonly text: Record.ReadonlyRecord<string, typeof TextRole.Type>;
    readonly parts: Record.ReadonlyRecord<string, typeof Part.Type>;
};

const spacing = { paddingBlock: 'padding-block', paddingInline: 'padding-inline', gap: 'spacing' } as const;

const resetChannels = Record.fromEntries([...Record.values(channels), 'border-width', 'gap', 'shadow', 'backdrop', 'underline'].map((channel) => [`--part-${channel}`, 'initial'] as const));

const layers = ['reset', 'tokens', 'base', 'vendor', 'effects', 'components', 'states', 'motion', 'app'] as const;

const genericFamilies: ReadonlySet<string> = new Set(['serif', 'sans-serif', 'cursive', 'fantasy', 'monospace', 'system-ui', 'emoji', 'math', 'fangsong', 'ui-serif', 'ui-sans-serif', 'ui-monospace', 'ui-rounded']);

const steps = ['xs', 's', 'm', 'l', 'xl'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const withDefault = <S extends Schema.Top>(schema: S, value: S['Encoded']) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(value)));

const partial = <Fields extends Schema.Struct.Fields>(fields: Fields) => Schema.Struct(fields).mapFields(Struct.map(Schema.optionalKey));

const bodyFont = withDefault(FontStack, { families: ['system-ui', 'sans-serif'] });

const Rules = Schema.Struct({
    color: withDefault(Schema.Struct(Struct.omit(ColorScheme.fields, ['viewing', 'colors', ...ColorScheme.ScaleName.literals])), {}),
    type: withDefault(
        Schema.Struct({
            progression: withDefault(TypeScale.fields.progression, { _tag: 'Fluid', width: { min: 320, max: 1440 }, size: { min: 16, max: 18 }, ratio: { min: 1.2, max: 1.25 }, relativeTo: 'viewport-width' }),
            range: withDefault(TypeScale.fields.range, { negative: 2, positive: 5 }),
            leading: withDefault(TypeScale.fields.leading, [
                { size: 11, ratio: 1.5 },
                { size: 55, ratio: 1.1 },
            ]),
            tracking: withDefault(TypeScale.fields.tracking, [
                { size: 11, em: 0 },
                { size: 55, em: -0.02 },
            ]),
        }).pipe(Schema.decodeTo(TypeScale)),
        {},
    ),
    fonts: withDefault(Schema.Struct({ body: bodyFont, heading: bodyFont, code: withDefault(FontStack, { families: ['ui-monospace', 'monospace'] }) }), {}),
    motion: Schema.toType(MotionScheme).pipe(Schema.withDecodingDefaultTypeKey(Effect.sync(() => MotionScheme.default))),
    space: withDefault(
        Schema.Struct({ ratio: withDefault(Ratio, 1.5), smaller: withDefault(Schema.Int.check(Schema.isGreaterThanOrEqualTo(3)), 3), larger: withDefault(Schema.Int.check(Schema.isGreaterThanOrEqualTo(3)), 4), pairs: withDefault(Schema.Array(Schema.Tuple([Schema.Int, Schema.Int])), []) }).check(
            Schema.makeFilter(({ smaller, larger, pairs }) => pairs.flat().every(Number.between({ minimum: -smaller, maximum: larger })) || { path: ['pairs'], issue: 'steps inside the space scale' }),
        ),
        {},
    ),
    radius: withDefault(Schema.Struct({ control: withDefault(Length, 0.375), popup: withDefault(Length, 0.5), surface: withDefault(Length, 0.75), controlRatio: withDefault(Length, 1 / 3) }), {}),
    metrics: withDefault(Schema.Record(Name, Schema.Union([Schema.Finite, Schema.TemplateLiteral([Schema.Finite, Schema.Literals(['px', 'rem', 'em', 'ch', 'lh', '%', 'dvi', 'dvb'])])])), {}),
    swatches: withDefault(Schema.Record(Name, Color.Input), {}),
    elevation: withDefault(Schema.Struct({ levels: withDefault(Schema.NonEmptyArray(Name), ['raised', 'floating', 'overlay', 'modal']), ratio: withDefault(Ratio, 2), strength: withDefault(Positive, 0.0625), shadows: withDefault(Schema.Record(Name, Schema.NonEmptyArray(Shadow)), {}) }), {}),
    material: Schema.optionalKey(Schema.Struct({ backdrops: withDefault(Schema.NonEmptyArray(Color.Input), ['black', 'white']), blur: withDefault(Length, 24), saturate: withDefault(Length, 1.75), veil: Schema.optionalKey(Schema.NonEmptyArray(ColorScheme.Token)) })),
    control: withDefault(Schema.Struct({ inset: withDefault(Length, 0.25) }), {}),
    target: withDefault(Schema.Struct({ minimum: withDefault(Length, 1.5), touch: withDefault(Length, 2.75), step: withDefault(Length, 0.25) }), {}),
    borderWidth: withDefault(Length, 1),
    focusRing: withDefault(Positive, 2),
    measure: withDefault(Positive, 50),
    zIndex: withDefault(Schema.NonEmptyArray(Name), ['raised', 'sticky']),
    sizes: withDefault(Schema.Record(Name, partial(Size.fields)), {}),
    densities: withDefault(Schema.Record(Name, partial(Density.fields)), {}),
    variants: withDefault(Schema.Record(Name, Paint), {}),
    text: withDefault(Schema.Record(Name, partial(TextRole.fields)), {}),
    parts: withDefault(Schema.Record(Name, Part), {}),
});

class Theme extends Schema.Class<Theme, { readonly brand: unique symbol }>('Theme')(Rules.fields) {
    static readonly base = base;

    static readonly genericFamilies = genericFamilies;

    static readonly #scheme = Function.memoize((theme: Theme) => ColorScheme.derive(theme.color));

    static readonly of = <const Own extends (typeof Rules)['Encoded']>(rules: Own): Theme & { readonly '~rules'?: Own } => decodeTheme(rules);

    static readonly read = (rules: Schema.JsonObject): Result.Result<Theme, Schema.SchemaError> => readTheme(rules);

    scheme(): Result.Result<ColorScheme, ColorError> {
        return Theme.#scheme(this);
    }

    toCss({ selector = ':root', declarations = 'registered', layer = 'tokens' }: { readonly selector?: string | undefined; readonly declarations?: 'registered' | 'unregistered' | undefined; readonly layer?: string | null | undefined } = {}): Result.Result<string, ColorError> {
        const { material: glass } = this;
        const schemeSelector = `${selector}, [data-scheme]`;
        return Result.flatMap(this.scheme(), (scheme) =>
            Result.map(Result.all({ colors: scheme.toCss({ selector: schemeSelector, declarations, layer: layer ?? undefined }), glassPaint: glass === undefined ? Result.succeed([]) : glassRules(schemeSelector, scheme, glass) }), ({ colors, glassPaint }) => {
                const spaces = this.#spaces();
                const tones = ['neutral', ...Struct.keys(scheme.tones)];
                const tokens = [rule(selector, this.#lengths()), rule(schemeSelector, this.#shadows()), ...glassPaint, ...this.#conditions(selector), ...this.#controls(selector, spaces), ...this.#paints(schemeSelector, tones)].join('\n');
                const registered = Record.collect(spaces, (name) => rule(`@property --space-${name}`, { syntax: "'<length>'", inherits: 'true', 'initial-value': '0px' }));
                return [...(layer === null ? [] : [`@layer ${layers.join(', ')};`]), colors, ...(declarations === 'registered' ? [...registered, ...this.#faces()] : []), layer === null ? tokens : `@layer ${layer} {\n${tokens}\n}`, this.motion.toCss({ selector, declarations, layer })].join('\n');
            }),
        );
    }

    // --- [SCALES]

    #lengths(): Record.ReadonlyRecord<string, string> {
        const { controlRatio, ...radii } = this.radius;
        const type = this.type.steps().flatMap(({ step, clamp, leading, tracking }) => Record.toEntries({ [`--text-${step}`]: clamp, [`--leading-${step}`]: leading.clamp, [`--tracking-${step}`]: tracking.clamp }));
        return {
            '--space-none': '0px',
            ...Record.mapEntries(this.metrics, (value, name) => [`--${name}`, `${value}`]),
            ...Record.mapEntries(this.swatches, (color, name) => [`--color-${name}`, color.toCss()]),
            ...Record.fromEntries(type),
            ...Record.mapEntries(this.fonts, (stack, role) => [`--font-${role}`, listFamilies(stack).map(family).join(', ')]),
            ...Record.mapEntries(radii, (radius, tier) => [`--radius-${tier}`, `${radius}rem`]),
            '--radius-control-ratio': `${controlRatio}`,
            '--radius-pill': '100vmax',
            ...Record.fromEntries(this.zIndex.map((name, index) => [`--z-index-${name}`, `${index + 1}`] as const)),
            '--border-width': `${this.borderWidth}px`,
            '--focus-ring': `${this.focusRing}px`,
            '--target-minimum': `${this.target.minimum}rem`,
            '--target-touch': `${this.target.touch}rem`,
            '--target-area': `${this.target.minimum}rem`,
            '--control-inset': `${this.control.inset}rem`,
            '--touch-step': '0rem',
            '--measure': `${this.measure}ch`,
        };
    }

    #shadows(): Record.ReadonlyRecord<string, string> {
        const { levels, ratio, strength, shadows } = this.elevation;
        const scale = levels.map((name, index) => {
            const offset = strength * ratio ** index;
            return [`--shadow-${name}`, `0 ${offset}rem ${offset * ratio}rem var(--color-shadow-key), 0 0 ${offset * ratio * 2}rem var(--color-shadow-ambient)`] as const;
        });
        return { ...Record.fromEntries(scale), ...Record.mapEntries(shadows, (entries, name) => [`--shadow-${name}`, entries.map(({ x = 0, y, blur, spread = 0, color }) => `${x}px ${y}px ${blur}px ${spread}px var(--color-${color})`).join(', ')]) };
    }

    #spaces(): Record.ReadonlyRecord<string, string> {
        const { ratio, smaller, larger, pairs } = this.space;
        const spacePairs = pairs.map(([from, to]) => ({ from, label: `${spaceName(from)}-${spaceName(to)}` }));
        return TypeScale.fields.progression.match(this.type.progression, {
            Static: ({ size }) => Record.fromIterableWith([...Array.range(-smaller, larger).map((from) => ({ from, label: spaceName(from) })), ...spacePairs], ({ from, label }) => [label, `${Number.round((size * ratio ** from) / 16, 4)}rem`]),
            Fluid: ({ width, size, ...fluid }) => {
                const { sizes, customPairs } = calculateSpaceScale({
                    minWidth: width.min,
                    maxWidth: width.max,
                    minSize: size.min,
                    maxSize: size.max,
                    ...Struct.pick(fluid, ['relativeTo']),
                    negativeSteps: Array.makeBy(smaller, (index) => ratio ** -(index + 1)),
                    positiveSteps: Array.makeBy(larger, (index) => ratio ** (index + 1)),
                    customSizes: spacePairs.map(({ label }) => label),
                });
                return Record.fromIterableWith([...sizes, ...customPairs], ({ label, clamp }) => [label, clamp]);
            },
        });
    }

    #faces(): readonly string[] {
        const faces = Record.fromIterableWith(Record.values(this.fonts), ({ families: [first], fallback }) => [first, fallback]);
        return Record.collect(faces, (first, fallback) => (fallback === undefined ? [] : [rule('@font-face', { 'font-family': family(`${first} fallback`), src: fallback.local.map((name) => `local(${quote(name)})`).join(', '), ...fallback.descriptors() })])).flat();
    }

    #conditions(selector: string): readonly string[] {
        return [`@media (prefers-contrast: more) { ${rule(selector, { '--border-width': `${this.borderWidth * 2}px`, '--focus-ring': `${this.focusRing * 1.5}px` })} }`, `@media (pointer: coarse) { ${rule(selector, { '--touch-step': `${this.target.step}rem`, '--target-area': `${this.target.touch}rem` })} }`];
    }

    // --- [TABLES]

    #row(option: string, name: string, declarations: Record.ReadonlyRecord<string, string>, defaultSelector?: string): string {
        return rule([...Array.fromNullishOr(defaultSelector), ...this.#partSelectors(option, name), `[data-${option}='${name}'][data-${option}]`].join(', '), declarations);
    }

    #partSelectors(option: string, name?: string): readonly string[] {
        return Record.collect(resolveTables(this).parts, (part, { [option]: value }) => (Predicate.isString(value) && (name ?? value) === value ? [/^[A-Z]/v.test(part) ? `.part-${part}` : `:where(.part-${part})`] : [])).flat();
    }

    #controls(selector: string, spaces: Record.ReadonlyRecord<string, string>): readonly string[] {
        const regions = [selector, '[data-density]', ...this.#partSelectors('density')];
        const sizeSelector = [...regions, '[data-size]', ...this.#partSelectors('size')].join(', ');
        const heightStep = 'var(--density-step) + var(--touch-step)';
        return [
            ...Record.collect(resolveTables(this).densities, (name, { control, space }) => this.#row('density', name, { '--density-step': `${control}rem`, '--density': `${space}` }, name === 'regular' ? selector : undefined)),
            rule(
                regions.join(', '),
                Record.mapEntries(spaces, (length, name) => [`--space-${name}`, `calc(${length} * var(--density))`]),
            ),
            ...Record.collect({ ...spaces, none: '0px' }, (name) => rule(`[data-gap='${name}']`, { '--gap': `var(--space-${name})` })),
            ...Record.collect(resolveTables(this).sizes, (name, { text, height, block, inline, gap }) =>
                this.#row(
                    'size',
                    name,
                    { '--control-font-size': `var(--text-${text})`, '--control-leading': `var(--leading-${text})`, '--control-tracking': `var(--tracking-${text})`, '--control-gap': `${gap}rem`, '--size-height': `${height}rem`, '--size-block': `${block}rem`, '--size-inline': `${inline}rem` },
                    name === 'm' ? selector : undefined,
                ),
            ),
            rule(sizeSelector, {
                '--control-size': `max(var(--target-minimum), var(--size-height) + ${heightStep})`,
                '--control-padding-block': `max(0px, var(--size-block) + (${heightStep}) / 2)`,
                '--control-padding-inline': `max(0px, var(--size-inline) + (${heightStep}) / 2)`,
                '--control-radius': 'min(var(--radius-control), var(--control-size) * var(--radius-control-ratio))',
            }),
        ];
    }

    #paints(schemeSelector: string, tones: readonly string[]): readonly string[] {
        const color = (token: string) => (isChannel(token) ? `var(--tone-${token})` : `var(--color-${token})`);
        return [
            ...tones.map((tone) => this.#row('tone', tone, Record.fromEntries(ColorScheme.ToneRole.literals.map((channel) => [`--tone-${channel}`, `var(--color-${tone}-${channel})`] as const)), tone === 'neutral' ? schemeSelector : undefined)),
            rule(`:where([class*='part-'])`, { ...resetChannels, '--gap': 'initial', ...Record.fromEntries(Record.values(spacing).map((name) => [`--part-${name}`, 'initial'] as const)) }),
            ...Record.collect(resolveTables(this).parts, (name, options) => {
                const values = Record.toEntries(spacing).flatMap(([key, property]) => {
                    const value = options[key];
                    return Predicate.isString(value) ? [[`--part-${property}`, `var(--space-${value})`] as const] : [];
                });
                return values.length === 0 ? [] : [rule(`.part-${name}`, Record.fromEntries(values))];
            }).flat(),
            ...Record.collect(resolveTables(this).variants, (name, { edge, elevation, underline = false, material: isGlass = false, ...paint }) =>
                this.#row('variant', name, {
                    ...resetChannels,
                    ...Record.fromEntries(Record.toEntries(channels).flatMap(([field, channel]) => Array.fromNullishOr(paint[field]).map((token) => [`--part-${channel}`, color(token)] as const))),
                    ...((isGlass || paint.border !== undefined) && { '--part-gap': '-1', '--part-border-width': edge === undefined ? 'var(--border-width)' : edges[edge] }),
                    ...(elevation !== undefined && { '--part-shadow': `var(--shadow-${elevation})` }),
                    ...(underline && { '--part-underline': 'underline' }),
                    ...(isGlass && { '--part-background': 'var(--glass-fill, var(--color-elevated))', '--part-border': 'var(--glass-hairline, var(--color-separator-strong))', '--part-backdrop': 'var(--glass-filter, none)' }),
                }),
            ),
            ...Record.collect(resolveTables(this).text, (name, { step, font, weight, color: textColor, case: textTransform, tracking }) =>
                rule(`:where(.part-${name})`, {
                    'font-family': `var(--font-${font})`,
                    'font-size': `var(--text-${step})`,
                    'line-height': `var(--leading-${step})`,
                    'letter-spacing': tracking === undefined ? `var(--tracking-${step})` : `${tracking}em`,
                    ...(weight !== undefined && { 'font-weight': `${weight}` }),
                    ...(textTransform !== undefined && { 'text-transform': textTransform }),
                    ...(textColor !== undefined && { '--part-text': color(textColor) }),
                }),
            ),
        ];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveTables = Function.memoize((theme: Theme) => ({
    sizes: merge<typeof Size.Type>(base.sizes, theme.sizes, base.sizes.m),
    densities: merge<typeof Density.Type>(base.densities, theme.densities, base.densities.regular),
    variants: merge<typeof Paint.Type>(base.variants, theme.variants, {}),
    text: merge<typeof TextRole.Type>(base.text, theme.text, { step: 0, font: 'body' }),
    parts: merge<typeof Part.Type>(base.parts, theme.parts, {}),
}));

const findUnresolved = (theme: Theme) => {
    const {
        type: { range },
        color,
        elevation,
        parts,
    } = theme;
    const tables = resolveTables(theme);
    const isInScale = Number.between({ minimum: -range.negative, maximum: range.positive });
    const optionRows: Record.ReadonlyRecord<string, object> = { size: tables.sizes, variant: tables.variants, density: tables.densities, tone: { ...color.tones, neutral: {} } };
    const isUnknown = (option: string, value: string | readonly string[]) => Predicate.isString(value) && optionRows[option] !== undefined && !(value in optionRows[option]);
    return [
        ...Record.collect(tables.text, (name, { step }) => (isInScale(step) ? [] : [{ path: ['text', name, 'step'], issue: 'a step of the type scale' }])),
        ...Record.collect(tables.sizes, (name, { text }) => (isInScale(text) ? [] : [{ path: ['sizes', name, 'text'], issue: 'a step of the type scale' }])),
        ...Record.collect(tables.variants, (name, paint) =>
            paint.elevation === undefined || elevation.levels.includes(paint.elevation) || Record.has(elevation.shadows, paint.elevation) ? [] : [{ path: ['variants', name, 'elevation'], issue: `one of ${[...elevation.levels, ...Record.keys(elevation.shadows)].join(', ')}` }],
        ),
        ...Record.collect(parts, (name, options) => Record.collect(options, (option, value) => (isUnknown(option, value) ? [{ path: ['parts', name, option], issue: `one of ${Object.keys(optionRows[option] ?? {}).join(', ')}` }] : [])).flat()),
    ].flat()[0];
};

const CheckedTheme = Theme.check(Schema.makeFilter(findUnresolved));

const decodeTheme = Schema.decodeSync(CheckedTheme, { onExcessProperty: 'error' });

const readTheme = Schema.decodeUnknownResult(CheckedTheme, { onExcessProperty: 'error' });

const isChannel = Schema.is(ColorScheme.ToneRole);

const edges = { 'block-start': 'var(--border-width) 0 0', 'block-end': '0 0 var(--border-width)', 'inline-start': '0 0 0 var(--border-width)', 'inline-end': '0 var(--border-width) 0 0' } as const;

const merge = <Row extends object>(rows: Record.ReadonlyRecord<string, Row>, overrides: Record.ReadonlyRecord<string, Partial<Row>>, defaults: Row): Record.ReadonlyRecord<string, Row> => ({ ...rows, ...Record.map(overrides, (row, name) => ({ ...defaults, ...rows[name], ...row })) });

const glassRules = (selector: string, scheme: ColorScheme, { backdrops, blur, saturate, veil }: NonNullable<Theme['material']>) =>
    Result.gen(function* () {
        const { fills, hairline, specular } = yield* material(scheme, { backdrops });
        const tint = veil === undefined ? undefined : (yield* material(scheme, { backdrops, mixRatios: [0], legible: veil })).fills[0];
        return [
            rule(selector, {
                '--glass-gradient': `linear-gradient(in oklab, ${fills.map((fill) => fill.toCss()).join(', ')})`,
                '--glass-fill': 'var(--glass-gradient)',
                '--glass-hairline': hairline.toCss(),
                '--glass-specular': specular.toCss(),
                '--glass-filter': `blur(${blur}px) saturate(${saturate})`,
                '--glass-rim': 'inset 0 var(--border-width) 0 var(--glass-specular), inset 0 0 0 var(--border-width) var(--glass-hairline)',
                ...(tint !== undefined && { '--glass-veil': tint.toCss() }),
            }),
            `@media (prefers-reduced-transparency: reduce), (prefers-contrast: more), (forced-colors: active) { ${rule(selector, { '--glass-fill': 'var(--color-elevated)', '--glass-filter': 'none' })} }`,
        ];
    });

const spaceName = (step: number): string => steps[step + 1] ?? (step < -1 ? `${-step}xs` : `${step - 2}xl`);

const listFamilies = ({ families: [first, ...rest], fallback }: typeof FontStack.Type): readonly string[] => (fallback === undefined ? [first, ...rest] : [first, `${first} fallback`, ...rest]);

const family = (name: string): string => (genericFamilies.has(name) ? name : quote(name));

const quote = (text: string): string => `"${text.replaceAll(/[\n\f\r"\\]/gv, (character) => `\\${character.charCodeAt(0).toString(16)} `)}"`;

const rule = (header: string, declarations: Record.ReadonlyRecord<string, string>): string => `${header} { ${Record.collect(declarations, (name, value) => `${name}: ${value};`).join(' ')} }`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Theme };
