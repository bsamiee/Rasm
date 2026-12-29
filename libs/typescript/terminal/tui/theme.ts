import type { OpenTui } from '@effect/ui-opentui';
import { type CliRenderer, createTextAttributes, measureEditText, RGBA, rgbToHex, SyntaxStyle, type TerminalColors, type ThemeMode, type ThemeTokenStyle, type WidthMethod } from '@opentui/core';
import { Color } from '@rasm/color/color';
import type { ColorError } from '@rasm/color/errors';
import type { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { ColorTerminal } from '@rasm/color/theme/terminal';
import { Format } from '@rasm/intl/format';
import { Array, Data, Effect, Iterable, Layer, Match, Option, Predicate, Record, Ref, Result, Schema, ScopedRef, Struct, UndefinedOr } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Component, UiAtom } from 'effect/ui';
import { TuiError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULTS = {
    measure: 75,
    border: 'single',
    format: new Format({}),
    glyphs: { mask: '•', selected: '✓', disabled: '×', more: '…' },
    spacing: { inset: 1, item: 2, group: 4 },
    syntax: [
        { scope: ['default', 'variable', 'constant', 'module', 'label'], foreground: 'neutral-text' },
        { scope: ['punctuation'], foreground: 'secondary' },
        { scope: ['comment', 'markup.quote'], foreground: 'muted', italic: true },
        { scope: ['markup.strong', 'markup.heading'], foreground: 'neutral-text', bold: true },
        { scope: ['markup.italic'], foreground: 'neutral-text', italic: true },
        { scope: ['markup.strikethrough'], foreground: 'neutral-text', strikethrough: true },
        { scope: ['markup.underline', 'markup.link'], foreground: 'neutral-text', underline: true },
        { scope: ['diff.plus'], foreground: 'success-text' },
        { scope: ['diff.minus'], foreground: 'danger-text' },
        { scope: ['diff.delta'], foreground: 'warning-text' },
        { scope: ['string', 'character', 'boolean', 'number', 'markup.raw'], foreground: 0 },
        { scope: ['type', 'attribute', 'property'], foreground: 1 },
        { scope: ['function', 'constructor', 'operator'], foreground: 2 },
        { scope: ['keyword', 'markup.list'], foreground: 3 },
        { scope: ['tag'], foreground: 4 },
    ],
} as const satisfies Style;

// --- [TYPES] ---------------------------------------------------------------------------

type Role = (typeof ColorScheme.Token)['Type'];

type Ground = (typeof ColorScheme.Background)['Type'];

interface Style {
    readonly measure: number;
    readonly border: NonNullable<OpenTui.TagStyleMap['box']['borderStyle']>;
    readonly format: Format;
    readonly glyphs: Record.ReadonlyRecord<'mask' | 'selected' | 'disabled' | 'more', string>;
    readonly spacing: Record.ReadonlyRecord<'inset' | 'item' | 'group', number>;
    readonly syntax: readonly (Omit<ThemeTokenStyle['style'], 'foreground'> & { readonly scope: readonly string[]; readonly foreground: Role | number })[];
}

type Settings = Pick<NonNullable<Parameters<typeof ColorScheme.derive>[0]>, 'canvas' | 'tones' | 'variant' | 'contrast' | 'contrastRequirements' | 'steps' | 'distinction'> & { readonly [Name in keyof Style]?: Style[Name] | undefined } & { readonly mode?: ThemeMode | undefined };

class TuiTheme extends Data.Class<Style & { readonly scheme: ColorScheme; readonly mode: ThemeMode; readonly background: Color; readonly terminal: Option.Option<ColorTerminal>; readonly aspect: number; readonly ground: Ground; readonly widthMethod: WidthMethod; readonly syntaxStyle: Option.Option<SyntaxStyle> }> {
    readonly #resolvedColors = new Map<string, RGBA>();

    readonly #grounds = new Map<Ground, TuiTheme>();

    static readonly of = ({
        depth,
        colors,
        aspect = 13 / 6,
        mode,
        canvas,
        measure = DEFAULTS.measure,
        border = DEFAULTS.border,
        format = DEFAULTS.format,
        glyphs = DEFAULTS.glyphs,
        spacing = DEFAULTS.spacing,
        syntax = DEFAULTS.syntax,
        ...scheme
    }: Settings & { readonly depth?: (typeof ColorTerminal.Encoded)['depth'] | undefined; readonly colors?: Partial<Pick<TerminalColors, 'defaultForeground' | 'defaultBackground' | 'palette'>> | undefined; readonly aspect?: number | undefined } = {}): Result.Result<TuiTheme, ColorError> => {
        const background = Option.getOrElse(TuiTheme.#reported(colors?.defaultBackground), () => Result.getOrThrow(Color.parse(rgbToHex(RGBA.defaultBackground()))));
        const resolvedMode = mode ?? ColorScheme.mode(background, Option.getOrUndefined(TuiTheme.#reported(colors?.defaultForeground)));
        const terminal = Option.map(Option.fromUndefinedOr(depth), (bits) => ColorTerminal.make({ depth: decodeDepth(bits), reported: Array.map(colors?.palette ?? [], (color) => TuiTheme.#reported(color)) }));
        return Result.map(
            ColorScheme.solve(resolvedMode, { ...scheme, canvas: { [resolvedMode]: background, ...canvas } }),
            (solution) => new TuiTheme({ scheme: solution, mode: resolvedMode, background, terminal, aspect, measure, border, format, glyphs, spacing, syntax, ground: Array.headNonEmpty(ColorScheme.Background.literals), widthMethod: 'unicode', syntaxStyle: Option.none() }),
        );
    };

    static readonly #detect = Effect.fnUntraced(function* (renderer: CliRenderer) {
        const bits = Match.value(renderer.capabilities).pipe(
            Match.withReturnType<(typeof ColorTerminal.Encoded)['depth']>(),
            Match.when({ rgb: true }, () => 24),
            Match.when({ ansi256: true }, () => 8),
            Match.orElse(() => 4),
        );
        const { canColor } = yield* TerminalCapabilities.TerminalCapabilities;
        const colors = yield* Effect.tryPromise({ try: () => renderer.getPalette({ size: bits === 24 ? 1 : 2 ** bits }), catch: TuiError.from({ _tag: 'Unavailable' }, 'terminal palette') });
        const aspect = UndefinedOr.map(renderer.resolution ?? undefined, ({ width, height }) => height / renderer.height / (width / renderer.width));
        return { colors, depth: canColor ? bits : undefined, mode: renderer.themeMode ?? undefined, aspect };
    });

    static readonly #reported = Schema.decodeUnknownOption(Color.Css);

    // --- [SHARING]

    static readonly #current = Atom.writable(
        () => Result.getOrThrow(TuiTheme.of()),
        (context, theme: TuiTheme) => context.setSelf(theme),
    ).pipe(Atom.keepAlive);

    static readonly shared = UiAtom.share(
        Atom.make((get) => get(TuiTheme.#current)),
        { name: 'Theme' },
    );

    static readonly Surface = Component.define({ name: 'Surface', props: Schema.Struct({ ground: ColorScheme.Background }), model: Schema.Null, message: Schema.Never, reads: { theme: TuiTheme.shared }, shares: ({ props, reads }): TuiTheme => reads.theme.on(props.ground) }).make({
        init: () => null,
        update: ($) => $.model,
    });

    static readonly reads = { theme: TuiTheme.shared, surface: { provider: TuiTheme.Surface, optional: true } } as const;

    static readonly from = ({ theme, surface = theme }: Component.SharedValues<typeof TuiTheme.reads>): TuiTheme => surface;

    static readonly layer = (theme?: TuiTheme | Parameters<typeof TuiTheme.of>[0]) =>
        Layer.effectDiscard(
            Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                registry.set(TuiTheme.#current, theme instanceof TuiTheme ? theme : yield* Effect.fromResult(TuiTheme.of(theme)));
            }),
        );

    static readonly attach = Effect.fnUntraced(function* (renderer: CliRenderer, initial: Settings | TuiTheme | ((detected: TuiTheme) => Settings) = {}) {
        const registry = yield* AtomRegistry.AtomRegistry;
        const settingsRef = yield* Ref.make(initial);
        const detectedOptions = yield* Ref.make<Parameters<typeof TuiTheme.of>[0]>({});
        const detect = Ref.get(settingsRef).pipe(Effect.flatMap((theme) => (theme instanceof TuiTheme ? Effect.void : Effect.flatMap(TuiTheme.#detect(renderer), (terminal) => Ref.set(detectedOptions, terminal)))));
        const themeWithSyntax = Effect.gen(function* () {
            const [source, terminal] = yield* Effect.all([Ref.get(settingsRef), Ref.get(detectedOptions)]);
            const settings = Predicate.isFunction(source) ? source(yield* Effect.fromResult(TuiTheme.of(terminal))) : source;
            const theme = settings instanceof TuiTheme ? settings : yield* Effect.fromResult(TuiTheme.of({ ...terminal, ...settings, mode: settings.mode ?? terminal?.mode }));
            const syntaxStyle = yield* Effect.acquireRelease(
                Effect.sync(() => SyntaxStyle.fromTheme(theme.#tokens(), renderer.nativeScene)),
                (style) => Effect.sync(() => style.destroy()),
            );
            return new TuiTheme({ ...theme, syntaxStyle: Option.some(syntaxStyle), widthMethod: renderer.widthMethod });
        });
        yield* Effect.ignore(detect, { log: true });
        const current = yield* ScopedRef.fromAcquire(themeWithSyntax);
        const publish = Effect.sync(() => {
            const theme = ScopedRef.getUnsafe(current);
            registry.set(TuiTheme.#current, theme);
            renderer.setBackgroundColor(theme.color('canvas'));
            const { selectionBg, selectionFg } = Option.isSome(theme.terminal) ? theme.paint({ selectionBg: 'accent-tint-pressed', selectionFg: 'neutral-text' }) : { selectionBg: undefined, selectionFg: undefined };
            renderer.setSelectionColors(selectionBg, selectionFg);
        });
        const refresh = current.pipe(ScopedRef.set(themeWithSyntax), Effect.andThen(publish));
        yield* publish;
        return { refresh: detect.pipe(Effect.andThen(refresh), Effect.ignore({ log: true })), setTheme: (theme: typeof initial) => Effect.flatMap(Ref.getAndSet(settingsRef, theme), (previous) => Effect.onError(refresh, () => Ref.set(settingsRef, previous))) };
    });

    // --- [PAINT]

    static readonly #rgba = ColorTerminal.Code.match({ Indexed: ({ index, color }) => RGBA.fromIndex(index, color.toHex()), Direct: ({ color }) => RGBA.fromHex(color.toHex()) });

    on(ground: Ground): TuiTheme {
        return ground === this.ground ? this : this.#grounds.getOrInsertComputed(ground, () => new TuiTheme({ ...this, ground }));
    }

    onNextGround(): TuiTheme {
        const { literals } = ColorScheme.Background;
        return this.on(literals[literals.indexOf(this.ground) + 1] ?? this.ground);
    }

    #solved(token: string, pair: AdaptiveColor): RGBA {
        return this.#resolvedColors.getOrInsertComputed(token, () =>
            Option.match(this.terminal, {
                onNone: () => (Option.isSome(this.scheme.requirement(token)) ? RGBA.defaultForeground() : RGBA.defaultBackground()),
                onSome: (terminal) =>
                    TuiTheme.#rgba(terminal.quantize(pair[this.mode], { background: terminal.quantize(this.scheme.colors[this.ground][this.mode]).color, requirement: Option.getOrUndefined(this.scheme.requirement(token)), separation: Option.getOrUndefined(this.scheme.separation(token, this.ground)) })),
            }),
        );
    }

    color(paint: Role | RGBA): RGBA {
        return paint instanceof RGBA ? paint : this.#solved(paint, this.scheme.colors[paint]);
    }

    tone(name: string, channel: (typeof ColorScheme.ToneRole)['Type']): Option.Option<RGBA> {
        const token = `${name}-${channel}`;
        return Option.map(Record.get(this.scheme.tokens(), token), (pair) => this.#solved(token, pair));
    }

    paint<const Name extends string>(roles: Record.ReadonlyRecord<Name, Role | RGBA>): Record.ReadonlyRecord<Name, RGBA> {
        return Record.map(roles, (role) => this.color(role));
    }

    series(scale: (typeof ColorScheme.ScaleName)['Type']): Array.NonEmptyReadonlyArray<RGBA> {
        const {
            [scale]: colors,
            colors: { canvas },
        } = this.scheme;
        return Option.match(this.terminal, {
            onNone: () => Array.map(colors, () => RGBA.defaultForeground()),
            onSome: (terminal) => {
                const background = terminal.quantize(canvas[this.mode]).color;
                return Array.map(colors, (color) => TuiTheme.#rgba(terminal.quantize(color[this.mode], { background })));
            },
        });
    }

    scrim(): Option.Option<RGBA> {
        return Option.map(this.terminal, () => RGBA.fromHex(this.scheme.colors.scrim[this.mode].toHex()));
    }

    #distinct(role: Role | RGBA, reference: Role | RGBA): boolean {
        return Option.isSome(this.terminal) && !this.color(role).equals(this.color(reference));
    }

    // --- [SPACING]

    space(step: keyof Style['spacing']): { readonly x: number; readonly y: number } {
        const x = this.spacing[step];
        return { x, y: Math.round(x / this.aspect) };
    }

    bounds({ x = 0, y = 0, width, height }: Partial<Pick<OpenTui.Rect, 'x' | 'y'>> & Pick<OpenTui.Rect, 'width' | 'height'>): OpenTui.Rect {
        const edge = this.space('inset');
        return { x: x + edge.x, y: y + edge.y, width: Math.max(0, width - 2 * edge.x), height: Math.max(0, height - 2 * edge.y) };
    }

    inset(step: keyof Style['spacing']): Pick<OpenTui.TagStyleMap['box'], 'paddingX' | 'paddingY'> {
        return Struct.renameKeys(this.space(step), { x: 'paddingX', y: 'paddingY' });
    }

    stack(direction: 'row' | 'column', step: keyof Style['spacing']): Pick<OpenTui.TagStyleMap['box'], 'flexDirection' | 'gap'> {
        const { x, y } = this.space(step);
        return { flexDirection: direction, gap: direction === 'row' ? x : y };
    }

    // --- [ELEMENTS]

    text(role: Role | RGBA = 'neutral-text', emphasis?: Parameters<typeof createTextAttributes>[0]): OpenTui.TagStyleMap['text'] {
        return { fg: this.color(role), attributes: createTextAttributes(emphasis) };
    }

    cells(text: string): number {
        return measureEditText(text, { widthMethod: this.widthMethod });
    }

    #truncate(text: string, cells: number): string {
        const { more } = this.glyphs;
        const widths = Iterable.scan(graphemes.segment(text), { width: this.cells(more), index: 0 }, ({ width }, { segment, index }) => ({ width: width + this.cells(segment), index }));
        return Iterable.findFirst(widths, ({ width }) => width > cells).pipe(Option.match({ onNone: () => text, onSome: ({ index }) => `${text.slice(0, index)}${more}` }));
    }

    box({ focused = false, border = 'separator-strong', title, bottomTitle, maxWidth = Infinity }: Pick<OpenTui.TagStyleMap['box'], 'title' | 'bottomTitle'> & { readonly maxWidth?: number | undefined; readonly focused?: boolean | undefined; readonly border?: Role | RGBA | undefined } = {}): OpenTui.TagStyleMap['box'] {
        const clearance = 4;
        const captions = Record.map({ title, bottomTitle }, (text) => UndefinedOr.map(text, (whole) => (this.cells(whole) + clearance <= maxWidth ? whole : this.#truncate(whole, maxWidth - clearance))));
        const { cue, rest, caption } = focused ? ({ cue: 'accent-border', rest: border, caption: 'neutral-text' } as const) : ({ cue: border, rest: 'separator-strong', caption: 'secondary' } as const);
        return {
            ...this.paint({ backgroundColor: this.ground, borderColor: cue, focusedBorderColor: 'accent-border', titleColor: caption }),
            border: true,
            borderStyle: cue !== rest && !this.#distinct(cue, rest) ? 'heavy' : this.border,
            ...captions,
            ...(maxWidth < Infinity && { maxWidth }),
            minWidth: Math.min(
                maxWidth,
                Record.values(captions).reduce((width, text) => (text === undefined ? width : Math.max(width, this.cells(text) + clearance)), 0),
            ),
        };
    }

    row({ highlighted = false, focused = false, selected = false, disabled = false, tone = 'neutral' }: Readonly<Partial<Record<'highlighted' | 'focused' | 'selected' | 'disabled', boolean | undefined>>> & { readonly tone?: (typeof ColorScheme.Tone)['Type'] | 'neutral' | undefined }): {
        readonly box: OpenTui.TagStyleMap['box'];
        readonly text: OpenTui.TagStyleMap['text'];
        readonly mark: string;
    } {
        const fill = focused ? 'accent-tint-pressed' : 'accent-tint';
        const hasFill = highlighted && this.#distinct(fill, this.ground);
        const enabled = { role: selected ? 'accent-text' : (`${tone}-text` as const), mark: selected ? this.glyphs.selected : ' ', bold: selected || (highlighted && focused) } as const;
        const { role, mark, bold } = disabled ? ({ role: hasFill ? 'neutral-text' : 'disabled', mark: this.glyphs.disabled, bold: false } as const) : enabled;
        return { box: hasFill ? { backgroundColor: this.color(fill) } : {}, text: this.text(role, { bold, inverse: highlighted && !hasFill }), mark };
    }

    field(): OpenTui.TagStyleMap['input'] & OpenTui.TagStyleMap['textarea'] {
        const control = this.onNextGround();
        return { ...control.paint({ focusedBackgroundColor: 'neutral-tint', textColor: 'neutral-text', focusedTextColor: 'neutral-text', placeholderColor: 'muted', cursorColor: 'accent-text', selectionBg: 'accent-tint-pressed', selectionFg: 'neutral-text' }), backgroundColor: this.color(control.ground) };
    }

    select(): OpenTui.TagStyleMap['select'] & OpenTui.TagStyleMap['tabSelect'] {
        return this.paint({ backgroundColor: this.ground, focusedBackgroundColor: this.ground, textColor: 'secondary', focusedTextColor: 'neutral-text', selectedBackgroundColor: 'accent-tint-pressed', selectedTextColor: 'neutral-text', selectedDescriptionColor: 'secondary', descriptionColor: 'muted' });
    }

    slider(): OpenTui.TagStyleMap['slider'] {
        return this.paint({ backgroundColor: this.ground, foregroundColor: 'separator-strong' });
    }

    scroll(): OpenTui.TagStyleMap['scrollbox'] {
        return { ...this.paint({ backgroundColor: this.ground }), scrollbarOptions: { trackOptions: this.paint({ backgroundColor: this.ground, foregroundColor: 'separator-strong' }) } };
    }

    code(): OpenTui.TagStyleMap['code'] & OpenTui.TagStyleMap['markdown'] {
        return { ...this.paint({ fg: 'neutral-text' }), ...this.syntaxStyle.pipe(Option.bindTo('syntaxStyle'), Option.getOrUndefined) };
    }

    diff(): OpenTui.TagStyleMap['diff'] {
        return { ...this.code(), ...this.paint({ lineNumberFg: 'muted', lineNumberBg: this.ground, contextBg: this.ground, addedBg: 'success-tint', removedBg: 'danger-tint', addedSignColor: 'success-text', removedSignColor: 'danger-text', selectionBg: 'accent-tint-pressed', selectionFg: 'neutral-text' }) };
    }

    #tokens(): ThemeTokenStyle[] {
        const hues = this.series('categorical');
        return this.syntax.map(({ scope, foreground, ...style }) => ({ scope: [...scope], style: { ...style, foreground: Predicate.isNumber(foreground) ? Array.getUnsafe(hues, foreground % hues.length) : this.color(foreground) } }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const graphemes = new Intl.Segmenter(undefined, { granularity: 'grapheme' });

const decodeDepth = Schema.decodeSync(ColorTerminal.fields.depth);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiTheme };
