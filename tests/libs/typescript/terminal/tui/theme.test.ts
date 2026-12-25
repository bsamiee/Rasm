import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { type CliRenderer, CliRenderEvents, RGBA, TextAttributes } from '@opentui/core';
import { createTestRenderer, setRendererCapabilities } from '@opentui/core/testing';
import { TuiHost } from '@rasm/tui/host';
import { TuiTheme } from '@rasm/tui/theme';
import { Array, Cause, Context, Effect, Fiber, Formatter, Layer, Logger, Number, Option, Queue, Result, Schema, Stream } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { AtomRegistry } from 'effect/reactivity';
import { TestConsole } from 'effect/testing';
import { vi } from 'vitest';
import { TestApp } from '#/test-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const make = (options: Parameters<typeof TuiTheme.of>[0] = {}) => Result.getOrThrow(TuiTheme.of({ ...options, colors: { defaultBackground: '#000000', defaultForeground: '#ffffff', ...options.colors } }));

const GroundName = OpenTui.component({ name: 'GroundName', model: Schema.Null, message: Schema.Never, reads: TuiTheme.reads }).make({ init: () => null, update: ($) => $.model, view: (h) => h.text(TuiTheme.from(h.reads).ground) });

const Nested = OpenTui.component({ name: 'Nested', model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.box.children(GroundName(h, { key: 'outside' }), TuiTheme.Surface(h, { key: 'panel', props: { ground: 'panel' }, view: () => h.box.children(h.text(' '), GroundName(h, {}), h.text(' '), TuiTheme.Surface(h, { props: { ground: 'elevated' }, view: () => GroundName(h, {}) })) })),
});

const terminalColors = (background: string, size: number) => ({
    palette: Array.replicate('#345678', size),
    defaultForeground: null,
    defaultBackground: background,
    cursorColor: null,
    mouseForeground: null,
    mouseBackground: null,
    tekForeground: null,
    tekBackground: null,
    highlightBackground: null,
    highlightForeground: null,
});

const attachTheme = Effect.fnUntraced(function* (renderer: CliRenderer, theme?: NonNullable<Parameters<typeof TuiHost.layerRenderer>[1]>['theme']) {
    const context = yield* Layer.build(TuiHost.layerRenderer(renderer, { theme })).pipe(Effect.orDie);
    const registry = Context.get(context, AtomRegistry.AtomRegistry);
    return { ...Context.get(context, TuiHost), theme: () => registry.get(TuiTheme.shared.atom), themes: AtomRegistry.toStream(registry, TuiTheme.shared.atom) };
});

const opened = Effect.acquireRelease(
    Effect.promise(() => createTestRenderer({ width: 30, height: 10 })),
    (setup) => Effect.promise(() => setup.dispose()),
).pipe(
    Effect.map(({ renderer }) => {
        vi.spyOn(renderer, 'getPalette').mockResolvedValue(terminalColors('#000000', 16));
        return renderer;
    }),
);

const MARKS = [
    { selected: false, disabled: false, mark: ' ' },
    { selected: true, disabled: false, mark: '✓' },
    { selected: false, disabled: true, mark: '×' },
    { selected: true, disabled: true, mark: '×' },
];

// --- [OPERATIONS] ----------------------------------------------------------------------

const channels = (color: unknown) => Array.filter([color], (value) => value instanceof RGBA).map((value) => value.toInts());

// --- [TESTS] ---------------------------------------------------------------------------

describe(TuiTheme, () => {
    it.each([
        { name: 'follows a light terminal', options: { colors: { defaultBackground: '#ffffff', defaultForeground: '#000000' } }, mode: 'light', painted: false },
        { name: 'follows a dark terminal', options: {}, mode: 'dark', painted: false },
        { name: 'paints a light canvas over a dark terminal on request', options: { mode: 'light' }, mode: 'light', painted: true },
        { name: 'paints a canvas that differs from the terminal', options: { canvas: { dark: '#18202c' } }, mode: 'dark', painted: true },
    ] as const)('$name', ({ options, mode, painted }) => {
        const theme = make(options);
        assert.deepStrictEqual({ mode: theme.mode, painted: !theme.scheme.canvas[theme.mode].equals(theme.background) }, { mode, painted });
    });

    it('stays within the sixteen slots of a 4-bit terminal', () => {
        const theme = make({ depth: 4 });
        const colors = [theme.color('canvas'), theme.color('neutral-text'), theme.color('accent-fill'), ...theme.series('categorical')];
        assert.deepStrictEqual(
            colors.map(({ intent, slot }) => ({ intent, stock: Number.between(slot, { minimum: 0, maximum: 15 }) })),
            colors.map(() => ({ intent: 'indexed', stock: true })),
        );
    });

    it('chooses separate terminalColors palette slots for the text and canvas', () => {
        const theme = make({ depth: 4, colors: { palette: Array.replicate('#080808', 16).with(3, '#fafafa').with(11, '#000000') } });
        assert.deepStrictEqual(
            [theme.color('neutral-text'), theme.color('canvas')].map((color) => [color.slot, color.toInts()]),
            [
                [3, [250, 250, 250, 255]],
                [11, [0, 0, 0, 255]],
            ],
        );
    });

    it.each([
        { depth: 24, intent: 'rgb', scrim: true },
        { depth: 8, intent: 'indexed', scrim: true },
        { depth: undefined, intent: 'default', scrim: false },
    ] as const)('paints every role as $intent at a depth of $depth, dimming what lies beneath a dialog: $scrim', ({ depth, intent, scrim }) => {
        const theme = make({ depth });
        const painted = [theme.color('neutral-text'), theme.color('canvas'), ...theme.series('categorical')];
        assert.deepStrictEqual(
            painted.map((color) => color.intent),
            painted.map(() => intent),
        );
        assert.strictEqual(Option.isSome(theme.scrim()), scrim);
    });

    it.each([{ depth: 24 }, { depth: 8 }, { depth: 4 }, { depth: undefined }] as const)('tells a lit, a marked, a disabled and a plain row apart at a depth of $depth, whatever else holds of a row', ({ depth }) => {
        const theme = make({ depth });
        const rows = [false, true].flatMap((highlighted) => MARKS.map(({ mark, ...row }) => ({ ...row, highlighted, mark })));
        assert.deepStrictEqual(
            rows.map(({ mark: _, ...row }) => {
                const { box, text, mark } = theme.row({ ...row, focused: true });
                return { lit: [channels(box.backgroundColor).length > 0, (Number.Number(text.attributes) & TextAttributes.INVERSE) !== 0].includes(true), mark };
            }),
            rows.map(({ highlighted, mark }) => ({ lit: highlighted, mark })),
        );
    });

    it('marks focus and danger by the line of a border where color is missing, and cuts a long title to the room it has', () => {
        const theme = make();
        assert.deepStrictEqual(
            [theme.box({ focused: true }), theme.box({ border: 'danger-border' }), theme.box()].map(({ borderStyle }) => borderStyle),
            ['heavy', 'heavy', 'single'],
        );
        assert.deepStrictEqual(
            [undefined, 20, 8].map((maxWidth) => theme.box({ title: 'Materials', maxWidth }).minWidth),
            [13, 13, 8],
        );
    });

    it('raises a field one ground above its own, up to the highest', () => {
        const theme = make({ depth: 24 });
        assert.deepStrictEqual(
            (['canvas', 'elevated'] as const).map((ground) => channels(theme.on(ground).field().backgroundColor)),
            [[theme.color('surface').toInts()], [theme.color('elevated').toInts()]],
        );
    });

    it.effect(
        'paints a component against the nearest surface it sits on',
        Effect.fnUntraced(function* () {
            const { root } = yield* TestApp.headless(OpenTuiPlay.make(Nested, {}), { width: 40, height: 4, theme: { depth: 24 } });
            assert.strictEqual(root.root.text(), 'canvas panel elevated');
        }),
    );

    it('spaces rows by the aspect of a cell', () => {
        const theme = make({ aspect: 0.5 });
        assert.deepStrictEqual(theme.space('inset'), { x: 1, y: 2 });
        assert.deepStrictEqual(theme.inset('item'), { paddingX: 2, paddingY: 4 });
        assert.deepStrictEqual(theme.stack('row', 'group'), { flexDirection: 'row', gap: 4 });
        assert.deepStrictEqual(theme.stack('column', 'group'), { flexDirection: 'column', gap: 8 });
        assert.deepStrictEqual(theme.bounds({ x: 3, y: 5, width: 20, height: 9 }), { x: 4, y: 7, width: 18, height: 5 });
        assert.deepStrictEqual(theme.bounds({ width: 1, height: 3 }), { x: 1, y: 2, width: 0, height: 0 });
    });

    it('reads a tone of its own by channel and paints with any color it is given', () => {
        const theme = make({ depth: 24, tones: { brand: '#7a5af8' } });
        const brand = Option.getOrThrow(theme.tone('brand', 'text'));
        assert.notDeepEqual(brand.toInts(), theme.color('accent-text').toInts());
        assert.strictEqual(theme.text(brand).fg, brand);
        assert.isTrue(Option.isNone(theme.tone('unknown', 'text')));
    });

    it.live.each([
        { name: 'direct RGB', caps: { rgb: true, ansi256: true }, canColor: true, paletteSize: 1, intent: 'rgb' },
        { name: '256 colors', caps: { rgb: false, ansi256: true }, canColor: true, paletteSize: 256, intent: 'indexed' },
        { name: '16 colors', caps: { rgb: false, ansi256: false }, canColor: true, paletteSize: 16, intent: 'indexed' },
        { name: 'no color where output refuses it', caps: { rgb: true, ansi256: true }, canColor: false, paletteSize: 1, intent: 'default' },
    ])(
        'detects $name and asks the terminal for a palette of $paletteSize',
        Effect.fnUntraced(function* ({ caps, canColor, paletteSize, intent }) {
            const renderer = yield* opened;
            setRendererCapabilities(renderer, caps);
            using palette = vi.spyOn(renderer, 'getPalette').mockResolvedValue(terminalColors('#000000', paletteSize));
            const { theme } = yield* attachTheme(renderer, { mode: 'light' }).pipe(Effect.provideService(TerminalCapabilities.TerminalCapabilities, { canColor, canAnimate: true, canPrompt: true }));
            assert.deepStrictEqual({ paletteRequests: palette.mock.calls, mode: theme().mode, intent: theme().color('neutral-text').intent }, { paletteRequests: [[{ size: paletteSize }]], mode: 'light', intent });
        }),
    );

    it.live(
        'follows the terminal to a new background, and keeps its theme where the terminal cannot tell',
        Effect.fnUntraced(function* () {
            const renderer = yield* opened;
            vi.spyOn(renderer, 'getPalette').mockResolvedValueOnce(terminalColors('#000000', 16)).mockResolvedValueOnce(terminalColors('#ffffff', 16)).mockRejectedValueOnce(new Error('suspended')).mockResolvedValue(terminalColors('#000000', 16));
            const { themes } = yield* attachTheme(renderer);
            const modes = yield* themes.pipe(
                Stream.map(({ mode }) => mode),
                Stream.take(3),
                Stream.runCollect,
                Effect.forkChild({ startImmediately: true }),
            );
            yield* Effect.sync(() => renderer.emit(CliRenderEvents.PALETTE)).pipe(Effect.replicateEffect(3, { discard: true }));
            assert.deepStrictEqual(yield* Fiber.join(modes), ['dark', 'light', 'dark']);
            assert.include(Formatter.format(yield* TestConsole.logLines), 'terminal palette');
        }, Effect.provide(TestConsole.layer)),
    );

    it.live(
        'keeps its syntax style and measures titles by the terminal through a theme a caller sets, freeing the old style',
        Effect.fnUntraced(function* () {
            const { theme, setTheme } = yield* attachTheme(yield* opened);
            const previous = Option.getOrThrow(theme().syntaxStyle);
            assert.strictEqual(previous.getStyle('comment')?.italic, true);
            yield* setTheme({ mode: 'light', measure: 60 });
            assert.deepStrictEqual([theme().mode, theme().measure], ['light', 60]);
            assert.deepStrictEqual(Option.getOrThrow(theme().syntaxStyle).getStyle('diff.minus')?.fg?.toInts(), theme().color('danger-text').toInts());
            assert.strictEqual(theme().box({ title: '123/456', bottomTitle: '界界界界' }).minWidth, 12);
            assert.throws(() => {
                previous.getStyle('comment');
            });
        }),
    );

    it.live(
        'asks a theme given as a function again at each change of the terminal, from the host and from a caller',
        Effect.fnUntraced(function* () {
            const renderer = yield* opened;
            const palette = vi.spyOn(renderer, 'getPalette').mockResolvedValue(terminalColors('#000000', 16));
            const measured = (measures: { readonly light: number; readonly dark: number }) => (detected: TuiTheme) => ({ measure: measures[detected.mode] });
            const { theme, themes, setTheme } = yield* attachTheme(renderer, measured({ light: 50, dark: 60 }));
            const turned = Effect.fnUntraced(function* (background: string) {
                const next = yield* themes.pipe(Stream.drop(1), Stream.runHead, Effect.forkChild({ startImmediately: true }));
                palette.mockResolvedValue(terminalColors(background, 16));
                renderer.emit(CliRenderEvents.PALETTE);
                return Option.map(yield* Fiber.join(next), ({ measure }) => measure);
            });
            assert.strictEqual(theme().measure, 60);
            assert.deepStrictEqual(yield* turned('#ffffff'), Option.some(50));
            yield* setTheme(measured({ light: 30, dark: 40 }));
            assert.strictEqual(theme().measure, 30);
            assert.deepStrictEqual(yield* turned('#000000'), Option.some(40));
        }),
    );

    it.live(
        'refuses a theme it cannot solve and keeps the one in use',
        Effect.fnUntraced(function* () {
            const { theme, setTheme } = yield* attachTheme(yield* opened, { mode: 'dark' });
            const previousTheme = theme();
            assert.strictEqual((yield* Effect.flip(setTheme({ tones: { accent: 'not-a-color' } })))._tag, 'ColorError');
            assert.strictEqual(theme(), previousTheme);
            yield* setTheme({ mode: 'light' });
            assert.strictEqual(theme().mode, 'light');
        }),
    );

    it.live(
        'stands without the palette of a terminal that tells none, and says so',
        Effect.fnUntraced(function* () {
            const renderer = yield* opened;
            const messages = yield* Queue.unbounded<string>();
            const logger = Logger.make(({ cause }) => {
                Queue.offerUnsafe(messages, Cause.pretty(cause));
            });
            vi.spyOn(renderer, 'getPalette').mockRejectedValue(new Error('no answer'));
            const { theme } = yield* attachTheme(renderer).pipe(Effect.provide(Logger.layer([logger])));
            assert.include(yield* Queue.take(messages), 'terminal palette: unavailable');
            assert.isTrue(Option.isSome(theme().syntaxStyle));
        }),
    );

    it.live(
        'frees its syntax style when its scope closes',
        Effect.fnUntraced(function* () {
            const renderer = yield* opened;
            const syntaxStyle = yield* attachTheme(renderer).pipe(
                Effect.map(({ theme }) => theme().syntaxStyle),
                Effect.scoped,
            );
            assert.throws(() => {
                Option.getOrThrow(syntaxStyle).getStyle('comment');
            });
        }),
    );
});
