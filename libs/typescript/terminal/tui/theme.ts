import type { OpenTui } from '@effect/ui-opentui';
import { type CliRenderer, CliRenderEvents, createTextAttributes, measureEditText, RGBA, rgbToHex, SyntaxStyle, type TerminalColors, type ThemeMode, type ThemeTokenStyle, type WidthMethod } from '@opentui/core';
import { Color } from '@rasm/color/color';
import type { ColorError } from '@rasm/color/errors';
import type { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Terminal } from '@rasm/color/theme/terminal';
import { Format } from '@rasm/format/format';
import { Array, Data, Effect, Match, Number, Option, Predicate, Record, Ref, Result, Schema, ScopedRef, Stream, Struct, UndefinedOr } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Component, UiAtom } from 'effect/ui';
import { TuiError } from '#/errors';
import { eventTarget } from '#/event-target';

// --- [VALUES] --------------------------------------------------------------------------

const CELL = { width: 6, height: 13 } as const;

const TITLE = { flank: 2 } as const;

const DEFAULTS = {
    measure: 75,
    border: 'single',
    format: new Format({}),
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

type Ground = (typeof ColorScheme.Ground)['Type'];

interface Style {
    readonly measure: number;
    readonly border: NonNullable<OpenTui.TagStyleMap['box']['borderStyle']>;
    readonly format: Format;
    readonly spacing: Record.ReadonlyRecord<'inset' | 'item' | 'group', number>;
    readonly syntax: readonly (Omit<ThemeTokenStyle['style'], 'foreground'> & { readonly scope: readonly string[]; readonly foreground: Role | number })[];
}

type Settings = Pick<NonNullable<Parameters<typeof ColorScheme.derive>[0]>, 'canvas' | 'tones' | 'variant' | 'contrast' | 'levels' | 'steps' | 'distinction'> & { readonly [Name in keyof Style]?: Style[Name] | undefined } & { readonly mode?: ThemeMode | undefined };

class TuiTheme extends Data.Class<Style & { readonly scheme: ColorScheme; readonly mode: ThemeMode; readonly background: Color; readonly terminal: Option.Option<Terminal>; readonly aspect: number; readonly ground: Ground; readonly widthMethod: WidthMethod; readonly syntaxStyle: Option.Option<SyntaxStyle> }> {
    readonly #painted = new Map<string, RGBA>();

    readonly #grounds = new Map<Ground, TuiTheme>();

    static readonly of = ({
        depth,
        colors,
        aspect = CELL.height / CELL.width,
        mode,
        canvas,
        measure = DEFAULTS.measure,
        border = DEFAULTS.border,
        format = DEFAULTS.format,
        spacing = DEFAULTS.spacing,
        syntax = DEFAULTS.syntax,
        ...scheme
    }: Settings & { readonly depth?: (typeof Terminal.Encoded)['depth'] | undefined; readonly colors?: Partial<Pick<TerminalColors, 'defaultForeground' | 'defaultBackground' | 'palette'>> | undefined; readonly aspect?: number | undefined } = {}): Result.Result<TuiTheme, ColorError> => {
        const background = Option.getOrElse(TuiTheme.#reported(colors?.defaultBackground), () => Result.getOrThrow(Color.parse(rgbToHex(RGBA.defaultBackground()))));
        const resolved = mode ?? ColorScheme.mode(background, Option.getOrUndefined(TuiTheme.#reported(colors?.defaultForeground)));
        const terminal = Option.map(Option.fromUndefinedOr(depth), (bits) => Terminal.make({ depth: decodeDepth(bits), reported: Array.map(colors?.palette ?? [], (color) => TuiTheme.#reported(color)) }));
        return Result.map(
            ColorScheme.solve(resolved, { ...scheme, canvas: { [resolved]: background, ...canvas } }),
            (derived) => new TuiTheme({ scheme: derived, mode: resolved, background, terminal, aspect, measure, border, format, spacing, syntax, ground: Array.headNonEmpty(ColorScheme.Ground.literals), widthMethod: 'unicode', syntaxStyle: Option.none() }),
        );
    };

    static readonly detect = Effect.fnUntraced(function* (renderer: CliRenderer) {
        const bits = Match.value(renderer.capabilities).pipe(
            Match.withReturnType<(typeof Terminal.Encoded)['depth']>(),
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

    static readonly atom = Atom.writable(
        () => Result.getOrThrow(TuiTheme.of()),
        (context, theme: TuiTheme) => context.setSelf(theme),
    ).pipe(Atom.keepAlive);

    static readonly shared = UiAtom.share(TuiTheme.atom, { name: 'Theme' });

    static readonly Surface = Component.define({ name: 'Surface', props: Schema.Struct({ ground: ColorScheme.Ground }), model: Schema.Null, message: Schema.Never, reads: { theme: TuiTheme.shared }, shares: ({ props, reads }): TuiTheme => reads.theme.on(props.ground) }).make({
        init: () => null,
        update: ($) => $.model,
    });

    static readonly reads = { theme: TuiTheme.shared, surface: { provider: TuiTheme.Surface, optional: true } } as const;

    static readonly from = ({ theme, surface = theme }: Component.SharedValues<typeof TuiTheme.reads>): TuiTheme => surface;

    static readonly attach = Effect.fnUntraced(function* (renderer: CliRenderer, initial: Settings | TuiTheme = {}) {
        const registry = yield* AtomRegistry.AtomRegistry;
        const chosen = yield* Ref.make(initial);
        const detected = yield* Ref.make<Parameters<typeof TuiTheme.of>[0]>({});
        const detect = Ref.get(chosen).pipe(Effect.flatMap((theme) => (theme instanceof TuiTheme ? Effect.void : Effect.flatMap(TuiTheme.detect(renderer), (terminal) => Ref.set(detected, terminal)))));
        const styled = Effect.gen(function* () {
            const [settings, terminal] = yield* Effect.all([Ref.get(chosen), Ref.get(detected)]);
            const theme = settings instanceof TuiTheme ? settings : yield* Effect.fromResult(TuiTheme.of({ ...terminal, ...settings, mode: settings.mode ?? terminal?.mode }));
            const syntaxStyle = yield* Effect.acquireRelease(
                Effect.sync(() => SyntaxStyle.fromTheme(theme.#tokens(), renderer.nativeScene)),
                (style) => Effect.sync(() => style.destroy()),
            );
            return new TuiTheme({ ...theme, syntaxStyle: Option.some(syntaxStyle), widthMethod: renderer.widthMethod });
        });
        yield* Effect.ignore(detect, { log: true });
        const current = yield* ScopedRef.fromAcquire(styled);
        const publish = Effect.sync(() => {
            const theme = ScopedRef.getUnsafe(current);
            registry.set(TuiTheme.atom, theme);
            renderer.setBackgroundColor(theme.color('canvas'));
            const { selectionBg, selectionFg } = Option.isSome(theme.terminal) ? theme.paint({ selectionBg: 'accent-tint-pressed', selectionFg: 'neutral-text' }) : { selectionBg: undefined, selectionFg: undefined };
            renderer.setSelectionColors(selectionBg, selectionFg);
        });
        const refresh = current.pipe(ScopedRef.set(styled), Effect.andThen(publish));
        yield* publish;
        yield* Effect.forEach(
            [CliRenderEvents.THEME_MODE, CliRenderEvents.PALETTE, CliRenderEvents.CAPABILITIES],
            (event) =>
                Stream.fromEventListener(eventTarget(renderer), event).pipe(
                    Stream.runForEach(() => detect.pipe(Effect.andThen(refresh), Effect.ignore({ log: true }))),
                    Effect.forkScoped({ startImmediately: true }),
                ),
            { discard: true },
        );
        return (theme: Settings | TuiTheme) => Effect.flatMap(Ref.getAndSet(chosen, theme), (previous) => Effect.onError(refresh, () => Ref.set(chosen, previous)));
    });

    // --- [PAINT]

    static readonly #rgba = Terminal.Code.match({ Indexed: ({ index, color }) => RGBA.fromIndex(index, color.toHex()), Direct: ({ color }) => RGBA.fromHex(color.toHex()) });

    on(ground: Ground): TuiTheme {
        return ground === this.ground ? this : this.#grounds.getOrInsertComputed(ground, () => new TuiTheme({ ...this, ground }));
    }

    raised(): TuiTheme {
        const { literals } = ColorScheme.Ground;
        return this.on(literals[literals.indexOf(this.ground) + 1] ?? this.ground);
    }

    #solved(token: string, pair: AdaptiveColor): RGBA {
        return this.#painted.getOrInsertComputed(token, () =>
            Option.match(this.terminal, {
                onNone: () => (Option.isSome(this.scheme.level(token)) ? RGBA.defaultForeground() : RGBA.defaultBackground()),
                onSome: (terminal) => TuiTheme.#rgba(terminal.quantize(pair[this.mode], { background: terminal.quantize(this.scheme.colors[this.ground][this.mode]).color, level: Option.getOrUndefined(this.scheme.level(token)), separation: Option.getOrUndefined(this.scheme.separation(token, this.ground)) })),
            }),
        );
    }

    color(paint: Role | RGBA): RGBA {
        return paint instanceof RGBA ? paint : this.#solved(paint, this.scheme.colors[paint]);
    }

    tone(name: string, channel: (typeof ColorScheme.Channel)['Type']): Option.Option<RGBA> {
        const token = `${name}-${channel}`;
        return Option.map(Record.get(this.scheme.tokens(), token), (pair) => this.#solved(token, pair));
    }

    paint<const Name extends string>(roles: Record.ReadonlyRecord<Name, Role | RGBA>): Record.ReadonlyRecord<Name, RGBA> {
        return Record.map(roles, (role) => this.color(role));
    }

    series(scale: (typeof ColorScheme.Scale)['Type']): Array.NonEmptyReadonlyArray<RGBA> {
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

    box({ focused = false, border = 'separator-strong', title, bottomTitle }: Pick<OpenTui.TagStyleMap['box'], 'title' | 'bottomTitle'> & { readonly focused?: boolean | undefined; readonly border?: Role | RGBA | undefined } = {}): OpenTui.TagStyleMap['box'] {
        const { cue, rest, caption } = focused ? ({ cue: 'accent-border', rest: border, caption: 'neutral-text' } as const) : ({ cue: border, rest: 'separator-strong', caption: 'secondary' } as const);
        return {
            ...this.paint({ backgroundColor: this.ground, borderColor: cue, focusedBorderColor: 'accent-border', titleColor: caption }),
            border: true,
            borderStyle: cue !== rest && !this.#distinct(cue, rest) ? 'heavy' : this.border,
            title,
            bottomTitle,
            minWidth: Number.ReducerMax.combineAll([0, ...[title, bottomTitle].filter(Predicate.isNotUndefined).map((text) => measureEditText(text, { widthMethod: this.widthMethod }) + 2 * TITLE.flank)]),
        };
    }

    row({ highlighted, focused }: { readonly highlighted: boolean; readonly focused: boolean }): { readonly box: OpenTui.TagStyleMap['box']; readonly text: OpenTui.TagStyleMap['text'] } {
        const fill = focused ? 'accent-tint-pressed' : 'accent-tint';
        const filled = highlighted && this.#distinct(fill, this.ground);
        return { box: filled ? { backgroundColor: this.color(fill) } : {}, text: this.text('neutral-text', { bold: highlighted && focused, inverse: highlighted && !filled }) };
    }

    field(): OpenTui.TagStyleMap['input'] & OpenTui.TagStyleMap['textarea'] {
        const control = this.raised();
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

const decodeDepth = Schema.decodeSync(Terminal.fields.depth);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiTheme };
