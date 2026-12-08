import type { OpenTui } from '@effect/ui-opentui';
import { type CliRenderer, CliRenderEvents, type ColorInput, DEFAULT_BACKGROUND_RGB, DEFAULT_FOREGROUND_RGB, RGBA, rgbToHex, type StyleDefinitionInput, SyntaxStyle, type TerminalColors, TextAttributes, type ThemeMode } from '@opentui/core';
import { Color } from '@rasm/color/color';
import { ColorScheme } from '@rasm/color/scheme';
import { Terminal } from '@rasm/color/terminal';
import { Array, Data, Effect, Function, Layer, Match, Option, pipe, Queue, Record, Result, Schema, type Scope, ScopedRef, Stream, Struct } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { UiAtom } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Roles = ColorScheme['dark'];

type Role = { readonly [K in keyof Roles]: Roles[K] extends Color ? K : never }[keyof Roles];

type Settings = { readonly seeds?: NonNullable<Parameters<typeof ColorScheme.derive>[0]>['seeds']; readonly mode?: ThemeMode | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SYNTAX = {
    default: { color: 'foreground' },
    comment: { color: 'muted', italic: true },
    string: { color: 'success' },
    'string.escape': { color: 'warning' },
    'string.regexp': { color: 'warning' },
    'string.special': { color: 'accent' },
    character: { color: 'success' },
    number: { color: 'warning' },
    boolean: { color: 'warning' },
    constant: { color: 'warning' },
    keyword: { color: 'accent' },
    operator: { color: 'secondary' },
    punctuation: { color: 'muted' },
    function: { color: 1 },
    type: { color: 2 },
    constructor: { color: 3 },
    module: { color: 4 },
    label: { color: 5 },
    variable: { color: 'foreground' },
    'variable.builtin': { color: 'danger' },
    'variable.parameter': { color: 'secondary' },
    property: { color: 'secondary' },
    attribute: { color: 'warning' },
    tag: { color: 'accent' },
    'markup.heading': { color: 'accent', bold: true },
    'markup.strong': { color: 'foreground', bold: true },
    'markup.italic': { color: 'foreground', italic: true },
    'markup.strikethrough': { color: 'muted', strikethrough: true },
    'markup.underline': { color: 'foreground', underline: true },
    'markup.link': { color: 'accent', underline: true },
    'markup.raw': { color: 'success' },
    'markup.quote': { color: 'muted', italic: true },
    'markup.list': { color: 'accent' },
} as const satisfies Record<string, Omit<StyleDefinitionInput, 'fg' | 'bg'> & { readonly color: Role | number }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const reported = (hex: string | null | undefined, fallback: readonly [number, number, number]) =>
    pipe(
        Option.fromNullishOr(hex),
        Option.flatMap((value) => Result.getSuccess(Color.parse(value))),
        Option.getOrElse(() => Result.getOrThrow(Color.parse(rgbToHex(RGBA.fromInts(...fallback))))),
    );

// --- [MODELS] --------------------------------------------------------------------------

class Theme extends Data.Class<{ readonly scheme: ColorScheme; readonly mode: ThemeMode; readonly terminal: Option.Option<Terminal>; readonly syntax: Option.Option<SyntaxStyle> }> {
    // --- [CONSTRUCTORS]

    static readonly of = ({ terminal, colors, seeds, mode }: Settings & { readonly terminal: Option.Option<Terminal>; readonly colors?: Pick<TerminalColors, 'defaultForeground' | 'defaultBackground'> | undefined }): Theme => {
        const background = reported(colors?.defaultBackground, DEFAULT_BACKGROUND_RGB);
        const resolved = mode ?? (background.luminance() < reported(colors?.defaultForeground, DEFAULT_FOREGROUND_RGB).luminance() ? 'dark' : 'light');
        return new Theme({ scheme: ColorScheme.derive({ seeds: { ...{ dark: { dark: background }, light: { light: background } }[resolved], ...seeds } }), mode: resolved, terminal, syntax: Option.none() });
    };

    static readonly detect = Effect.fnUntraced(function* (renderer: CliRenderer, settings: Settings = {}) {
        const { canColor } = yield* TerminalCapabilities.TerminalCapabilities;
        const { depth, size } = Match.value({ rgb: renderer.capabilities?.rgb === true, ansi256: renderer.capabilities?.ansi256 === true }).pipe(
            Match.when({ rgb: true }, () => ({ depth: 24, size: 1 })),
            Match.when({ ansi256: true }, () => ({ depth: 8, size: 2 ** 8 })),
            Match.orElse(() => ({ depth: 4, size: 2 ** 4 })),
        );
        const colors = yield* Effect.promise(() => renderer.getPalette({ size }));
        const terminal = yield* Effect.when(Schema.decodeUnknownEffect(Terminal)({ depth, reported: colors.palette }), Effect.succeed(canColor)).pipe(Effect.orDie);
        return Theme.of({ ...settings, colors, terminal });
    });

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
                        Effect.sync(
                            () =>
                                new Theme({
                                    ...theme,
                                    syntax: Option.some(
                                        SyntaxStyle.fromStyles(
                                            Record.map(SYNTAX, ({ color, ...attributes }) => ({ ...attributes, ...Option.match(typeof color === 'number' ? Array.get(theme.series('chart'), color) : Option.some(theme.color(color)), { onNone: () => ({}), onSome: (fg) => ({ fg }) }) })),
                                            renderer.nativeScene,
                                        ),
                                    ),
                                }),
                        ),
                        ({ syntax }) =>
                            Effect.sync(() => {
                                Option.match(syntax, { onNone: Function.constVoid, onSome: (style) => style.destroy() });
                            }),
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

    static readonly #paint = Function.memoize((theme: Theme) => {
        const roles = theme.scheme[theme.mode];
        const paint = Option.match(theme.terminal, {
            onNone:
                () =>
                (_: Color, role: keyof Roles): ColorInput =>
                    Option.isSome(theme.scheme.level(role)) ? RGBA.defaultForeground() : RGBA.defaultBackground(),
            onSome: (terminal) => {
                const background = terminal.quantize(roles.canvas).color;
                return (color: Color, role: keyof Roles) =>
                    Terminal.Code.match(terminal.quantize(color, { background, ...Option.match(theme.scheme.level(role), { onNone: () => ({}), onSome: (level) => ({ level }) }) }), {
                        Indexed: ({ index, color: entry }): ColorInput => RGBA.fromIndex(index, entry.toHex({ collapse: false })),
                        Direct: ({ color: entry }): ColorInput => entry.toHex({ collapse: false }),
                    });
            },
        });
        return {
            roles: Record.map(
                Struct.pick(
                    roles,
                    Record.keys(roles).filter((key): key is Role => Schema.is(Color)(roles[key])),
                ),
                (color, role) => paint(color, role),
            ),
            series: Record.map(Struct.pick(roles, ['chart', 'sequential', 'diverging']), (colors, role) => Array.map(colors, (color) => paint(color, role))),
        };
    });

    color(role: Role): ColorInput {
        return Theme.#paint(this).roles[role];
    }

    series(role: Exclude<keyof Roles, Role>): Array.NonEmptyReadonlyArray<ColorInput> {
        return Theme.#paint(this).series[role];
    }

    // --- [STYLES]

    text(role: Role = 'foreground', attributes: number = TextAttributes.NONE): OpenTui.TagStyleMap['text'] {
        return { fg: this.color(role), attributes };
    }

    box({ surface = 'panel', border = 'border', focused = false }: { readonly surface?: Role | undefined; readonly border?: Role | false | undefined; readonly focused?: boolean | undefined } = {}): OpenTui.TagStyleMap['box'] {
        return {
            backgroundColor: this.color(surface),
            ...(border === false ? { border: false } : { border: true, borderColor: this.color(focused ? 'borderFocused' : border), focusedBorderColor: this.color('borderFocused'), titleColor: this.color(focused ? 'accent' : 'secondary'), ...(Option.isNone(this.terminal) && focused ? { borderStyle: 'double' } : {}) }),
        };
    }

    row({ selected, focused }: { readonly selected: boolean; readonly focused: boolean }): { readonly box: OpenTui.TagStyleMap['box']; readonly text: OpenTui.TagStyleMap['text'] } {
        const emphasis = (focused ? TextAttributes.BOLD : TextAttributes.NONE) | (Option.isNone(this.terminal) ? TextAttributes.INVERSE : TextAttributes.NONE);
        return selected ? { box: { backgroundColor: this.color(focused ? 'selected' : 'highlight') }, text: this.text('foreground', emphasis) } : { box: {}, text: this.text() };
    }

    field(): OpenTui.TagStyleMap['input'] & OpenTui.TagStyleMap['textarea'] {
        return {
            backgroundColor: this.color('surface'),
            focusedBackgroundColor: this.color('hover'),
            textColor: this.color('foreground'),
            focusedTextColor: this.color('foreground'),
            placeholderColor: this.color('muted'),
            cursorColor: this.color('accent'),
            selectionBg: this.color('selected'),
            selectionFg: this.color('foreground'),
        };
    }

    select(): OpenTui.TagStyleMap['select'] & OpenTui.TagStyleMap['tabSelect'] {
        return {
            backgroundColor: this.color('surface'),
            focusedBackgroundColor: this.color('surface'),
            textColor: this.color('secondary'),
            focusedTextColor: this.color('foreground'),
            selectedBackgroundColor: this.color('selected'),
            selectedTextColor: this.color('foreground'),
            selectedDescriptionColor: this.color('secondary'),
            descriptionColor: this.color('muted'),
        };
    }

    scroll(): OpenTui.TagStyleMap['scrollbox'] {
        return { ...this.box({ border: false }), scrollbarOptions: { trackOptions: { backgroundColor: this.color('surface'), foregroundColor: this.color('border') } } };
    }

    code(): OpenTui.TagStyleMap['code'] & OpenTui.TagStyleMap['markdown'] {
        return { fg: this.color('foreground'), ...Option.match(this.syntax, { onNone: () => ({}), onSome: (syntaxStyle) => ({ syntaxStyle }) }) };
    }

    diff(): OpenTui.TagStyleMap['diff'] {
        return {
            ...this.code(),
            lineNumberFg: this.color('muted'),
            lineNumberBg: this.color('surface'),
            contextBg: this.color('canvas'),
            addedBg: this.color('highlight'),
            removedBg: this.color('dangerSurface'),
            addedSignColor: this.color('success'),
            removedSignColor: this.color('danger'),
            selectionBg: this.color('selected'),
            selectionFg: this.color('foreground'),
        };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Theme };
