import type { OpenTui } from '@effect/ui-opentui';
import { type CliRenderer, CliRenderEvents, createTextAttributes, DEFAULT_BACKGROUND_RGB, DEFAULT_FOREGROUND_RGB, RGBA, rgbToHex, SyntaxStyle, type TerminalColors, type ThemeMode, type ThemeTokenStyle } from '@opentui/core';
import { Color } from '@rasm/color/color';
import { ColorScheme } from '@rasm/color/scheme';
import { Terminal } from '@rasm/color/terminal';
import { Array, Data, Effect, Function, Layer, Match, Number, Option, pipe, Queue, Record, Result, Schema, type Scope, ScopedRef, Stream } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { UiAtom } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Roles = ColorScheme['dark'];

type Role = { readonly [K in keyof Roles]: Roles[K] extends Color ? K : never }[keyof Roles];

type Settings = Pick<NonNullable<Parameters<typeof ColorScheme.derive>[0]>, 'seeds' | 'variant' | 'contrast'> & { readonly mode?: ThemeMode | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CELL = { width: 6, height: 13 } as const;

const SYNTAX = {
    body: ['default', 'variable', 'constant', 'module', 'label'],
    punctuation: ['punctuation'],
    comments: ['comment', 'markup.quote'],
    highlighted: [['string', 'character', 'boolean', 'number', 'markup.raw'], ['type', 'attribute', 'property'], ['function', 'constructor', 'operator'], ['keyword', 'markup.list'], ['tag']],
    markup: {
        'markup.strong': { bold: true },
        'markup.heading': { bold: true },
        'markup.italic': { italic: true },
        'markup.strikethrough': { strikethrough: true },
        'markup.underline': { underline: true },
        'markup.link': { underline: true },
    },
    diff: { 'diff.plus': 'success', 'diff.minus': 'danger', 'diff.delta': 'warning' } satisfies Readonly<Record<string, Role>>,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Ground = Schema.Literals(['canvas', 'surface', 'panel', 'overlay', 'elevated']);

const Step = Schema.Literals(['inset', 'item', 'group']);

class Theme extends Data.Class<{ readonly scheme: ColorScheme; readonly mode: ThemeMode; readonly terminal: Option.Option<Terminal>; readonly aspect: number; readonly syntax: Option.Option<SyntaxStyle> }> {
    // --- [SCHEMAS]

    static readonly Ground = Ground;

    static readonly Step = Step;

    static readonly measure = 75;

    static readonly elevation = (depth: number): (typeof Ground)['Type'] => {
        const first = Ground.literals.indexOf('overlay');
        return Array.getUnsafe(Ground.literals, Number.clamp(first + depth - 1, { minimum: first, maximum: Ground.literals.length - 1 }));
    };

    // --- [CONSTRUCTORS]

    static readonly of = ({ terminal, colors, aspect = CELL.height / CELL.width, mode, seeds, ...scheme }: Settings & { readonly terminal: Option.Option<Terminal>; readonly colors?: Pick<TerminalColors, 'defaultForeground' | 'defaultBackground'> | undefined; readonly aspect?: number | undefined }): Theme => {
        const background = Theme.#reported(colors?.defaultBackground, DEFAULT_BACKGROUND_RGB);
        const resolved = mode ?? (background.luminance() < Theme.#reported(colors?.defaultForeground, DEFAULT_FOREGROUND_RGB).luminance() ? 'dark' : 'light');
        return new Theme({ scheme: ColorScheme.derive({ ...scheme, seeds: { ...{ dark: { dark: background }, light: { light: background } }[resolved], ...seeds } }), mode: resolved, terminal, aspect, syntax: Option.none() });
    };

    static readonly detect = Effect.fnUntraced(function* (renderer: CliRenderer, settings: Settings = {}) {
        const { canColor } = yield* TerminalCapabilities.TerminalCapabilities;
        const depth = Match.value({ rgb: renderer.capabilities?.rgb === true, ansi256: renderer.capabilities?.ansi256 === true }).pipe(
            Match.when({ rgb: true }, () => 24 as const),
            Match.when({ ansi256: true }, () => 8 as const),
            Match.orElse(() => 4 as const),
        );
        const colors = yield* Effect.promise(() => renderer.getPalette({ size: depth === 24 ? 0 : 2 ** depth }));
        const terminal = yield* Effect.when(Schema.decodeEffect(Terminal)({ depth, reported: colors.palette }), Effect.succeed(canColor)).pipe(Effect.orDie);
        const aspect = Option.fromNullishOr(renderer.resolution).pipe(
            Option.map(({ width, height }) => height / renderer.height / (width / renderer.width)),
            Option.getOrUndefined,
        );
        return Theme.of({ ...settings, mode: settings.mode ?? renderer.themeMode ?? undefined, colors, terminal, aspect });
    });

    static readonly #reported = (hex: string | null | undefined, fallback: readonly [number, number, number]) =>
        pipe(
            Option.fromNullishOr(hex),
            Option.flatMap((value) => Result.getSuccess(Color.parse(value))),
            Option.getOrElse(() => Result.getOrThrow(Color.parse(rgbToHex(RGBA.fromInts(...fallback))))),
        );

    // --- [STATE]

    static readonly atom = Atom.writable(
        () => Theme.of({ terminal: Option.none() }),
        (context, theme: Theme) => context.setSelf(theme),
    ).pipe(Atom.keepAlive);

    static readonly shared = UiAtom.share(Theme.atom, { name: 'Theme' });

    static readonly layer = <E, R>(renderer: CliRenderer, source: Effect.Effect<Theme, E, R>): Layer.Layer<never, E, Exclude<R, Scope.Scope> | AtomRegistry.AtomRegistry> =>
        Layer.effectDiscard(
            Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const bound = Effect.flatMap(source, (theme) =>
                    Effect.acquireRelease(
                        Effect.sync(() => new Theme({ ...theme, syntax: Option.some(SyntaxStyle.fromTheme(theme.#tokens(), renderer.nativeScene)) })),
                        ({ syntax }) => Effect.sync(() => Option.match(syntax, { onNone: Function.constVoid, onSome: (style) => style.destroy() })),
                    ),
                );
                const publish = Effect.fnUntraced(function* (current: ScopedRef.ScopedRef<Theme>) {
                    const theme = yield* ScopedRef.get(current);
                    registry.set(Theme.atom, theme);
                    renderer.setBackgroundColor(theme.color('canvas'));
                });
                const current = yield* ScopedRef.fromAcquire(bound);
                yield* publish(current);
                yield* Stream.callback<void>((queue) => {
                    const push = () => {
                        Queue.offerUnsafe(queue, undefined);
                    };
                    return Effect.acquireRelease(
                        Effect.sync(() => {
                            renderer.on(CliRenderEvents.THEME_MODE, push).on(CliRenderEvents.PALETTE, push).on(CliRenderEvents.CAPABILITIES, push);
                        }),
                        () =>
                            Effect.sync(() => {
                                renderer.off(CliRenderEvents.THEME_MODE, push).off(CliRenderEvents.PALETTE, push).off(CliRenderEvents.CAPABILITIES, push);
                            }),
                    );
                }).pipe(
                    Stream.runForEach(() => ScopedRef.set(current, bound).pipe(Effect.andThen(publish(current)))),
                    Effect.forkScoped,
                );
            }),
        );

    // --- [PAINT]

    static readonly #rgba = Terminal.Code.match({
        Indexed: ({ index, color }) => RGBA.fromIndex(index, color.toHex({ collapse: false })),
        Direct: ({ color }) => RGBA.fromHex(color.toHex({ collapse: false })),
    });

    static readonly #paint = Function.memoize((theme: Theme) => {
        const roles = theme.scheme[theme.mode];
        const painted = new Map<(typeof Ground)['Type'], Map<Role, RGBA>>();
        return (role: Role, ground: (typeof Ground)['Type']): RGBA =>
            painted
                .getOrInsertComputed(ground, () => new Map())
                .getOrInsertComputed(role, () =>
                    Option.match(theme.terminal, {
                        onNone: () => (Option.isSome(theme.scheme.level(role)) ? RGBA.defaultForeground() : RGBA.defaultBackground()),
                        onSome: (terminal) => Theme.#rgba(terminal.quantize(roles[role], { background: terminal.quantize(roles[ground]).color, ...Option.match(theme.scheme.level(role), { onNone: () => ({}), onSome: (level) => ({ level }) }) })),
                    }),
                );
    });

    color(role: Role, ground: (typeof Ground)['Type'] = Array.headNonEmpty(Ground.literals)): RGBA {
        return Theme.#paint(this)(role, ground);
    }

    series(role: Exclude<keyof Roles, Role>): Array.NonEmptyReadonlyArray<RGBA> {
        return Option.match(this.terminal, {
            onNone: () => Array.map(this.scheme[this.mode][role], () => RGBA.defaultForeground()),
            onSome: (terminal) => Array.map(this.scheme[this.mode][role], (color) => Theme.#rgba(terminal.quantize(color, { background: terminal.quantize(this.scheme[this.mode].canvas).color }))),
        });
    }

    scrim(): Option.Option<RGBA> {
        return Option.map(this.terminal, () => RGBA.fromHex(this.scheme[this.mode].scrim.toHex({ collapse: false, alpha: true })));
    }

    #distinct(role: Role, reference: Role, ground: (typeof Ground)['Type']): boolean {
        return !this.color(role, ground).equals(this.color(reference, ground));
    }

    // --- [TOKENS]

    space(step: (typeof Step)['Type']): { readonly x: number; readonly y: number } {
        const x = 2 ** Step.literals.indexOf(step);
        return { x, y: Math.round(x / this.aspect) };
    }

    inset(step: (typeof Step)['Type']): Pick<OpenTui.TagStyleMap['box'], 'paddingX' | 'paddingY'> {
        const { x, y } = this.space(step);
        return { paddingX: x, paddingY: y };
    }

    stack(direction: 'row' | 'column', step: (typeof Step)['Type']): Pick<OpenTui.TagStyleMap['box'], 'flexDirection' | 'gap'> {
        const { x, y } = this.space(step);
        return { flexDirection: direction, gap: direction === 'row' ? x : y };
    }

    bounds({ width, height }: { readonly width: number; readonly height: number }): Pick<OpenTui.TagStyleMap['box'], 'maxWidth' | 'maxHeight'> {
        const { x, y } = this.space('inset');
        return { maxWidth: Math.max(0, width - 2 * x), maxHeight: Math.max(0, height - 2 * y) };
    }

    // --- [STYLES]

    text(role: Role = 'foreground', { ground, emphasis = {} }: { readonly ground?: (typeof Ground)['Type'] | undefined; readonly emphasis?: Parameters<typeof createTextAttributes>[0] | undefined } = {}): OpenTui.TagStyleMap['text'] {
        return { fg: this.color(role, ground), attributes: createTextAttributes(emphasis) };
    }

    frame({ ground = Array.headNonEmpty(Ground.literals), focused = false, border = 'border' }: { readonly ground?: (typeof Ground)['Type'] | undefined; readonly focused?: boolean | undefined; readonly border?: Role | undefined } = {}): OpenTui.TagStyleMap['box'] {
        const cue = focused ? 'borderFocused' : border;
        return {
            backgroundColor: this.color(ground, ground),
            border: true,
            borderColor: this.color(cue, ground),
            focusedBorderColor: this.color('borderFocused', ground),
            titleColor: this.color(focused ? 'foreground' : 'secondary', ground),
            ...(focused && !this.#distinct('borderFocused', border, ground) ? { borderStyle: 'heavy' } : {}),
        };
    }

    row({ ground = Array.headNonEmpty(Ground.literals), selected, focused }: { readonly ground?: (typeof Ground)['Type'] | undefined; readonly selected: boolean; readonly focused: boolean }): { readonly box: OpenTui.TagStyleMap['box']; readonly text: OpenTui.TagStyleMap['text'] } {
        const fill = focused ? 'selected' : 'highlight';
        return Match.value({ selected, shown: this.#distinct(fill, ground, ground) }).pipe(
            Match.when({ selected: false }, () => ({ box: {}, text: this.text('foreground', { ground }) })),
            Match.when({ shown: true }, () => ({ box: { backgroundColor: this.color(fill, ground) }, text: this.text('foreground', { ground, emphasis: { bold: focused } }) })),
            Match.orElse(() => ({ box: {}, text: this.text('foreground', { ground, emphasis: { bold: focused, inverse: true } }) })),
        );
    }

    field(ground: (typeof Ground)['Type'] = Array.headNonEmpty(Ground.literals)): OpenTui.TagStyleMap['input'] & OpenTui.TagStyleMap['textarea'] {
        const control = Array.getUnsafe(Ground.literals, Math.min(Ground.literals.indexOf(ground) + 1, Ground.literals.length - 1));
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

    select(ground: (typeof Ground)['Type'] = Array.headNonEmpty(Ground.literals)): OpenTui.TagStyleMap['select'] & OpenTui.TagStyleMap['tabSelect'] {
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

    scroll(ground: (typeof Ground)['Type'] = Array.headNonEmpty(Ground.literals)): OpenTui.TagStyleMap['scrollbox'] {
        return { backgroundColor: this.color(ground, ground), scrollbarOptions: { trackOptions: { backgroundColor: this.color(ground, ground), foregroundColor: this.color('border', ground) } } };
    }

    code(ground: (typeof Ground)['Type'] = Array.headNonEmpty(Ground.literals)): OpenTui.TagStyleMap['code'] & OpenTui.TagStyleMap['markdown'] {
        return { fg: this.color('foreground', ground), ...Option.match(this.syntax, { onNone: () => ({}), onSome: (syntaxStyle) => ({ syntaxStyle }) }) };
    }

    diff(ground: (typeof Ground)['Type'] = Array.headNonEmpty(Ground.literals)): OpenTui.TagStyleMap['diff'] {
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
        return [
            { scope: [...SYNTAX.body], style: { foreground: this.color('foreground') } },
            { scope: [...SYNTAX.punctuation], style: { foreground: this.color('secondary') } },
            { scope: [...SYNTAX.comments], style: { foreground: this.color('muted'), italic: true } },
            ...SYNTAX.highlighted.map((scope, index) => ({ scope: [...scope], style: { foreground: Array.getUnsafe(hues, index % hues.length) } })),
            ...Record.collect(SYNTAX.markup, (scope, emphasis) => ({ scope: [scope], style: { foreground: this.color('foreground'), ...emphasis } })),
            ...Record.collect(SYNTAX.diff, (scope, role) => ({ scope: [scope], style: { foreground: this.color(role) } })),
        ];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Theme };
