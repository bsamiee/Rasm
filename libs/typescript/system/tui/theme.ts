import type { OpenTui } from '@effect/ui-opentui';
import { type CliRenderer, CliRenderEvents, createTextAttributes, measureEditText, RGBA, rgbToHex, SyntaxStyle, type TerminalColors, type ThemeMode, type ThemeTokenStyle, type WidthMethod } from '@opentui/core';
import { Color } from '@rasm/color/color';
import type { ColorError } from '@rasm/color/errors';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Terminal } from '@rasm/color/theme/terminal';
import { Array, Data, Effect, Layer, Match, Number, Option, Queue, Result, Schema, type Scope, ScopedRef, Stream, Struct, UndefinedOr } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { UiAtom } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Role = Parameters<ColorScheme['token']>[0];

type Ground = (typeof ColorScheme.Ground)['Type'];

type Settings = Pick<NonNullable<Parameters<typeof ColorScheme.derive>[0]>, 'seeds' | 'variant' | 'contrast'> & { readonly mode?: ThemeMode | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CELL = { width: 6, height: 13 } as const;

const TITLE = { flank: 2 } as const;

const SYNTAX: { readonly roles: readonly { readonly scope: ThemeTokenStyle['scope']; readonly style: Omit<ThemeTokenStyle['style'], 'foreground'> & { readonly foreground: Role } }[]; readonly series: readonly ThemeTokenStyle['scope'][] } = {
    roles: [
        { scope: ['default', 'variable', 'constant', 'module', 'label'], style: { foreground: 'foreground' } },
        { scope: ['punctuation'], style: { foreground: 'secondary' } },
        { scope: ['comment', 'markup.quote'], style: { foreground: 'muted', italic: true } },
        { scope: ['markup.strong', 'markup.heading'], style: { foreground: 'foreground', bold: true } },
        { scope: ['markup.italic'], style: { foreground: 'foreground', italic: true } },
        { scope: ['markup.strikethrough'], style: { foreground: 'foreground', strikethrough: true } },
        { scope: ['markup.underline', 'markup.link'], style: { foreground: 'foreground', underline: true } },
        { scope: ['diff.plus'], style: { foreground: 'success' } },
        { scope: ['diff.minus'], style: { foreground: 'danger' } },
        { scope: ['diff.delta'], style: { foreground: 'warning' } },
    ],
    series: [['string', 'character', 'boolean', 'number', 'markup.raw'], ['type', 'attribute', 'property'], ['function', 'constructor', 'operator'], ['keyword', 'markup.list'], ['tag']],
};

// --- [MODELS] --------------------------------------------------------------------------

const decodeTerminal = Schema.decodeEffect(Terminal);

const Canvas = Schema.TaggedUnion({ Terminal: { color: Color }, Painted: { terminal: Color, color: Color } });

class Theme extends Data.Class<{ readonly scheme: ColorScheme; readonly mode: ThemeMode; readonly canvas: (typeof Canvas)['Type']; readonly terminal: Option.Option<Terminal>; readonly aspect: number; readonly syntax: Option.Option<SyntaxStyle>; readonly widthMethod: Option.Option<WidthMethod> }> {
    // --- [SCHEMAS]

    static readonly Step = Schema.Literals(['inset', 'item', 'group']);

    static readonly Canvas = Canvas;

    static readonly measure = 75;

    static readonly #ground: Ground = Array.headNonEmpty(ColorScheme.Ground.literals);

    static readonly elevation = (depth: number): Ground => Array.getUnsafe(ColorScheme.Raised.literals, Number.clamp(depth - 1, { minimum: 0, maximum: ColorScheme.Raised.literals.length - 1 }));

    // --- [CONSTRUCTORS]

    static readonly of = ({
        terminal,
        colors,
        aspect = CELL.height / CELL.width,
        mode,
        seeds,
        ...scheme
    }: Settings & { readonly terminal: Option.Option<Terminal>; readonly colors?: Pick<TerminalColors, 'defaultForeground' | 'defaultBackground'> | undefined; readonly aspect?: number | undefined }): Result.Result<Theme, ColorError> => {
        const background = Option.getOrElse(Theme.#reported(colors?.defaultBackground), () => Result.getOrThrow(Color.parse(rgbToHex(RGBA.defaultBackground()))));
        const resolved = mode ?? ColorScheme.mode(background, Option.getOrUndefined(Theme.#reported(colors?.defaultForeground)));
        return Result.map(
            ColorScheme.solve(resolved, { ...scheme, seeds: { [resolved]: background, ...seeds } }),
            (derived) =>
                new Theme({
                    scheme: derived,
                    mode: resolved,
                    canvas: derived.seeds[resolved].equals(background) ? Canvas.cases.Terminal.make({ color: background }) : Canvas.cases.Painted.make({ terminal: background, color: derived.seeds[resolved] }),
                    terminal,
                    aspect,
                    syntax: Option.none(),
                    widthMethod: Option.none(),
                }),
        );
    };

    static readonly detect = Effect.fnUntraced(function* (renderer: CliRenderer, settings: Settings = {}) {
        const depth = Match.value(renderer.capabilities).pipe(
            Match.withReturnType<(typeof Terminal.Encoded)['depth']>(),
            Match.when({ rgb: true }, () => 24),
            Match.when({ ansi256: true }, () => 8),
            Match.orElse(() => 4),
        );
        const colors = yield* Effect.promise(() => renderer.getPalette({ size: depth === 24 ? 1 : 2 ** depth }));
        const terminal = yield* Effect.when(
            decodeTerminal({ depth, reported: depth === 24 ? [] : colors.palette }),
            TerminalCapabilities.TerminalCapabilities.useSync(({ canColor }) => canColor),
        ).pipe(Effect.orDie);
        const aspect = UndefinedOr.map(renderer.resolution ?? undefined, ({ width, height }) => height / renderer.height / (width / renderer.width));
        return yield* Effect.fromResult(Theme.of({ ...settings, mode: settings.mode ?? renderer.themeMode ?? undefined, colors, terminal, aspect }));
    });

    static readonly #reported = Schema.decodeUnknownOption(Color.Css);

    // --- [STATE]

    static readonly atom = Atom.writable(
        () => Result.getOrThrow(Theme.of({ terminal: Option.none() })),
        (context, theme: Theme) => context.setSelf(theme),
    ).pipe(Atom.keepAlive);

    static readonly shared = UiAtom.share(Theme.atom, { name: 'Theme' });

    static readonly layer = <E, R>(renderer: CliRenderer, source: Effect.Effect<Theme, E, R>): Layer.Layer<never, E, Exclude<R, Scope.Scope> | AtomRegistry.AtomRegistry> =>
        Layer.effectDiscard(
            Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const bound = Effect.flatMap(source, (theme) =>
                    Effect.acquireRelease(
                        Effect.sync(() => SyntaxStyle.fromTheme(theme.#tokens(), renderer.nativeScene)),
                        (style) => Effect.sync(() => style.destroy()),
                    ).pipe(Effect.map((style) => new Theme({ ...theme, syntax: Option.some(style), widthMethod: Option.some(renderer.widthMethod) }))),
                );
                const current = yield* ScopedRef.fromAcquire(bound);
                const publish = Effect.sync(() => {
                    const theme = ScopedRef.getUnsafe(current);
                    registry.set(Theme.atom, theme);
                    renderer.setBackgroundColor(theme.color('canvas'));
                });
                yield* publish;
                yield* Stream.callback<void>((queue) => {
                    const push = () => {
                        Queue.offerUnsafe(queue, undefined);
                    };
                    return Effect.forEach(
                        [CliRenderEvents.THEME_MODE, CliRenderEvents.PALETTE, CliRenderEvents.CAPABILITIES],
                        (event) =>
                            Effect.acquireRelease(
                                Effect.sync(() => renderer.on(event, push)),
                                () => Effect.sync(() => renderer.off(event, push)),
                            ),
                        { discard: true },
                    );
                }).pipe(
                    Stream.runForEach(() => current.pipe(ScopedRef.set(bound), Effect.andThen(publish))),
                    Effect.forkScoped,
                );
            }),
        );

    // --- [PAINT]

    static readonly #rgba = Terminal.Code.match({
        Indexed: ({ index, color }) => RGBA.fromIndex(index, color.toHex()),
        Direct: ({ color }) => RGBA.fromHex(color.toHex()),
    });

    readonly #painted = new Map<Ground, Map<Role, RGBA>>();

    color(role: Role, ground: Ground = Theme.#ground): RGBA {
        const roles = this.scheme[this.mode];
        return this.#painted
            .getOrInsertComputed(ground, () => new Map())
            .getOrInsertComputed(role, () =>
                Option.match(this.terminal, {
                    onNone: () => (Option.isSome(this.scheme.level(role)) ? RGBA.defaultForeground() : RGBA.defaultBackground()),
                    onSome: (terminal) =>
                        Theme.#rgba(
                            terminal.quantize(roles[role], {
                                background: terminal.quantize(roles[ground]).color,
                                level: Option.getOrUndefined(this.scheme.level(role)),
                                separation: Option.getOrUndefined(this.scheme.separation(role, ground)),
                            }),
                        ),
                }),
            );
    }

    series(role: Exclude<keyof ColorScheme['dark'], Role>): Array.NonEmptyReadonlyArray<RGBA> {
        const { [role]: colors, canvas } = this.scheme[this.mode];
        return Option.match(this.terminal, {
            onNone: () => Array.map(colors, () => RGBA.defaultForeground()),
            onSome: (terminal) => {
                const background = terminal.quantize(canvas).color;
                return Array.map(colors, (color) => Theme.#rgba(terminal.quantize(color, { background })));
            },
        });
    }

    scrim(): Option.Option<RGBA> {
        return Option.map(this.terminal, () => RGBA.fromHex(this.scheme[this.mode].scrim.toHex()));
    }

    #distinct(role: Role, reference: Role, ground: Ground): boolean {
        return Option.isSome(this.terminal) && !this.color(role, ground).equals(this.color(reference, ground));
    }

    // --- [TOKENS]

    space(step: (typeof Theme.Step)['Type']): { readonly x: number; readonly y: number } {
        const x = 2 ** Theme.Step.literals.indexOf(step);
        return { x, y: Math.round(x / this.aspect) };
    }

    inset(step: (typeof Theme.Step)['Type']): Pick<OpenTui.TagStyleMap['box'], 'paddingX' | 'paddingY'> {
        return Struct.renameKeys(this.space(step), { x: 'paddingX', y: 'paddingY' });
    }

    stack(direction: 'row' | 'column', step: (typeof Theme.Step)['Type']): Pick<OpenTui.TagStyleMap['box'], 'flexDirection' | 'gap'> {
        const { x, y } = this.space(step);
        return { flexDirection: direction, gap: direction === 'row' ? x : y };
    }

    bounds({ width, height }: { readonly width: number; readonly height: number }): Pick<OpenTui.TagStyleMap['box'], 'maxWidth' | 'maxHeight'> {
        const { x, y } = this.space('inset');
        return { maxWidth: Math.max(0, width - 2 * x), maxHeight: Math.max(0, height - 2 * y) };
    }

    // --- [STYLES]

    text(role: Role = 'foreground', { ground, emphasis }: { readonly ground?: Ground | undefined; readonly emphasis?: Parameters<typeof createTextAttributes>[0] } = {}): OpenTui.TagStyleMap['text'] {
        return { fg: this.color(role, ground), attributes: createTextAttributes(emphasis) };
    }

    frame({ ground = Theme.#ground, focused = false, border = 'border', title, bottomTitle }: Pick<OpenTui.TagStyleMap['box'], 'title' | 'bottomTitle'> & { readonly ground?: Ground | undefined; readonly focused?: boolean | undefined; readonly border?: Role | undefined } = {}): OpenTui.TagStyleMap['box'] {
        const { cue, rest, caption } = focused ? ({ cue: 'borderFocused', rest: border, caption: 'foreground' } as const) : ({ cue: border, rest: 'border', caption: 'secondary' } as const);
        return {
            backgroundColor: this.color(ground, ground),
            border: true,
            borderColor: this.color(cue, ground),
            borderStyle: cue !== rest && !this.#distinct(cue, rest, ground) ? 'heavy' : undefined,
            focusedBorderColor: this.color('borderFocused', ground),
            titleColor: this.color(caption, ground),
            title,
            bottomTitle,
            minWidth: this.widthMethod.pipe(
                Option.map((widthMethod) => UndefinedOr.makeReducer(Number.ReducerMax).combineAll([title, bottomTitle].map(UndefinedOr.map((text) => measureEditText(text, { widthMethod }) + 2 * TITLE.flank)))),
                Option.getOrUndefined,
            ),
        };
    }

    row({ ground = Theme.#ground, selected, focused }: { readonly ground?: Ground | undefined; readonly selected: boolean; readonly focused: boolean }): { readonly box: OpenTui.TagStyleMap['box']; readonly text: OpenTui.TagStyleMap['text'] } {
        const fill = focused ? 'selected' : 'highlight';
        const filled = selected && this.#distinct(fill, ground, ground);
        return { box: filled ? { backgroundColor: this.color(fill, ground) } : {}, text: this.text('foreground', { ground, emphasis: { bold: selected && focused, inverse: selected && !filled } }) };
    }

    field(ground: Ground = Theme.#ground): OpenTui.TagStyleMap['input'] & OpenTui.TagStyleMap['textarea'] {
        const control = ColorScheme.Ground.literals[ColorScheme.Ground.literals.indexOf(ground) + 1] ?? ground;
        return {
            backgroundColor: this.color(control, ground),
            focusedBackgroundColor: this.color('hover', control),
            textColor: this.color('foreground', control),
            focusedTextColor: this.color('foreground', control),
            placeholderColor: this.color('muted', control),
            cursorColor: this.color('accent', control),
            selectionBg: this.color('selected', control),
            selectionFg: this.color('foreground', control),
        };
    }

    select(ground: Ground = Theme.#ground): OpenTui.TagStyleMap['select'] & OpenTui.TagStyleMap['tabSelect'] {
        return {
            backgroundColor: this.color(ground, ground),
            focusedBackgroundColor: this.color(ground, ground),
            textColor: this.color('secondary', ground),
            focusedTextColor: this.color('foreground', ground),
            selectedBackgroundColor: this.color('selected', ground),
            selectedTextColor: this.color('foreground', ground),
            selectedDescriptionColor: this.color('secondary', ground),
            descriptionColor: this.color('muted', ground),
        };
    }

    scroll(ground: Ground = Theme.#ground): OpenTui.TagStyleMap['scrollbox'] {
        return { backgroundColor: this.color(ground, ground), scrollbarOptions: { trackOptions: { backgroundColor: this.color(ground, ground), foregroundColor: this.color('border', ground) } } };
    }

    code(ground?: Ground): OpenTui.TagStyleMap['code'] & OpenTui.TagStyleMap['markdown'] {
        return { fg: this.color('foreground', ground), ...this.syntax.pipe(Option.bindTo('syntaxStyle'), Option.getOrUndefined) };
    }

    diff(ground: Ground = Theme.#ground): OpenTui.TagStyleMap['diff'] {
        return {
            ...this.code(ground),
            lineNumberFg: this.color('muted', ground),
            lineNumberBg: this.color(ground, ground),
            contextBg: this.color(ground, ground),
            addedBg: this.color('highlight', ground),
            removedBg: this.color('dangerSurface', ground),
            addedSignColor: this.color('success', ground),
            removedSignColor: this.color('danger', ground),
            selectionBg: this.color('selected', ground),
            selectionFg: this.color('foreground', ground),
        };
    }

    #tokens(): ThemeTokenStyle[] {
        const hues = this.series('chart');
        return [...SYNTAX.roles.map(({ scope, style }) => ({ scope, style: { ...style, foreground: this.color(style.foreground) } })), ...SYNTAX.series.map((scope, index) => ({ scope, style: { foreground: Array.getUnsafe(hues, index % hues.length) } }))];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Theme };
