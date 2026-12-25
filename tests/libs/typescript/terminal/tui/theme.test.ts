import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { CliRenderEvents, createTextAttributes, RGBA } from '@opentui/core';
import { createTestRenderer, setRendererCapabilities } from '@opentui/core/testing';
import { TuiTheme } from '@rasm/tui/theme';
import { Array, Context, Effect, Fiber, Formatter, Layer, Number, Option, Result, Schema, Stream } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { AtomRegistry } from 'effect/reactivity';
import { TestConsole } from 'effect/testing';
import { vi } from 'vitest';
import { headlessApp } from '#/headless-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const make = (options: Parameters<typeof TuiTheme.of>[0] = {}) => Result.getOrThrow(TuiTheme.of({ ...options, colors: { defaultBackground: '#000000', defaultForeground: '#ffffff', ...options.colors } }));

const GroundName = OpenTui.component({ name: 'GroundName', model: Schema.Null, message: Schema.Never, reads: TuiTheme.reads }).make({ init: () => null, update: ($) => $.model, view: (h) => h.text(TuiTheme.from(h.reads).ground) });

const Nested = OpenTui.component({ name: 'Nested', model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.box.children(GroundName(h, { key: 'outside' }), TuiTheme.Surface(h, { key: 'panel', props: { ground: 'panel' }, view: () => h.box.children(h.text(' '), GroundName(h, {}), h.text(' '), TuiTheme.Surface(h, { props: { ground: 'elevated' }, view: () => GroundName(h, {}) })) })),
});

const reported = (background: string, size: number) => ({ palette: Array.replicate('#345678', size), defaultForeground: null, defaultBackground: background, cursorColor: null, mouseForeground: null, mouseBackground: null, tekForeground: null, tekBackground: null, highlightBackground: null, highlightForeground: null });

const attached = Effect.fnUntraced(function* (...parameters: Parameters<typeof TuiTheme.attach>) {
    const context = yield* Layer.build(AtomRegistry.layer);
    const registry = Context.get(context, AtomRegistry.AtomRegistry);
    const set = yield* TuiTheme.attach(...parameters).pipe(Effect.provideContext(context));
    return { set, theme: () => registry.get(TuiTheme.atom), themes: AtomRegistry.toStream(registry, TuiTheme.atom) };
});

const opened = Effect.acquireRelease(
    Effect.promise(() => createTestRenderer({ width: 30, height: 10 })),
    (setup) => Effect.promise(() => setup.dispose()),
).pipe(Effect.map(({ renderer }) => renderer));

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

    it('refuses a tone that is not a color', () => {
        const refusal = Result.getFailure(TuiTheme.of({ tones: { accent: 'not-a-color' } }));
        assert.deepStrictEqual(
            Option.map(refusal, ({ _tag }) => _tag),
            Option.some('ColorError'),
        );
    });

    it('stays within the sixteen slots of a 4-bit terminal', () => {
        const theme = make({ depth: 4 });
        const colors = [theme.color('canvas'), theme.color('neutral-text'), theme.color('accent-fill'), ...theme.series('categorical')];
        assert.deepStrictEqual(
            colors.map(({ intent, slot }) => ({ intent, stock: Number.between(slot, { minimum: 0, maximum: 15 }) })),
            colors.map(() => ({ intent: 'indexed', stock: true })),
        );
    });

    it('chooses separate reported palette slots for the text and canvas', () => {
        const theme = make({ depth: 4, colors: { palette: Array.replicate('#080808', 16).with(3, '#fafafa').with(11, '#000000') } });
        assert.deepStrictEqual(
            [theme.color('neutral-text'), theme.color('canvas')].map((color) => [color.slot, color.toInts()]),
            [
                [3, [250, 250, 250, 255]],
                [11, [0, 0, 0, 255]],
            ],
        );
    });

    it('writes direct RGB over a scrim at 24 bits', () => {
        const theme = make({ depth: 24 });
        assert.strictEqual(theme.color('neutral-text').intent, 'rgb');
        assert.isTrue(Option.isSome(theme.scrim()));
    });

    it('uses terminal defaults and no scrim when color is disabled', () => {
        const theme = make();
        assert.isTrue(theme.color('neutral-text').equals(RGBA.defaultForeground()));
        assert.isTrue(theme.color('canvas').equals(RGBA.defaultBackground()));
        assert.isTrue(theme.series('categorical').every((color) => color.equals(RGBA.defaultForeground())));
        assert.isTrue(Option.isNone(theme.scrim()));
    });

    it('marks focus, danger, and the highlighted row by shape where color is missing', () => {
        const theme = make();
        assert.strictEqual(theme.box({ focused: true }).borderStyle, 'heavy');
        assert.strictEqual(theme.box({ border: 'danger-border' }).borderStyle, 'heavy');
        assert.strictEqual(theme.box().borderStyle, 'single');
        assert.deepStrictEqual(theme.row({ highlighted: true, focused: false }).text.attributes, createTextAttributes({ inverse: true }));
        assert.deepStrictEqual(theme.row({ highlighted: true, focused: true }).text.attributes, createTextAttributes({ inverse: true, bold: true }));
        assert.deepStrictEqual(theme.row({ highlighted: false, focused: true }).text.attributes, createTextAttributes({}));
    });

    it('fills a highlighted row where its color stands out from the canvas', () => {
        const theme = make({ depth: 24 });
        const highlighted = theme.row({ highlighted: true, focused: true });
        assert.instanceOf(highlighted.box.backgroundColor, RGBA);
        assert.isFalse(highlighted.box.backgroundColor.equals(theme.color('canvas')));
        assert.strictEqual(highlighted.text.attributes, createTextAttributes({ bold: true }));
    });

    it('raises a field one ground above its own, up to the highest', () => {
        const theme = make({ depth: 24 });
        const canvas = theme.on('canvas').field().backgroundColor;
        const elevated = theme.on('elevated').field().backgroundColor;
        assert.instanceOf(canvas, RGBA);
        assert.isTrue(canvas.equals(theme.color('surface')));
        assert.instanceOf(elevated, RGBA);
        assert.isTrue(elevated.equals(theme.on('elevated').color('elevated')));
    });

    it.effect(
        'paints a component against the nearest surface it sits on',
        Effect.fnUntraced(function* () {
            const { root } = yield* headlessApp(OpenTuiPlay.make(Nested, {}), { width: 40, height: 4, theme: { depth: 24 } });
            assert.strictEqual(root.root.text(), 'canvas panel elevated');
        }),
    );

    it('spaces rows by the aspect of a cell', () => {
        const theme = make({ aspect: 0.5 });
        assert.deepStrictEqual(theme.space('inset'), { x: 1, y: 2 });
        assert.deepStrictEqual(theme.inset('item'), { paddingX: 2, paddingY: 4 });
        assert.deepStrictEqual(theme.stack('row', 'group'), { flexDirection: 'row', gap: 4 });
        assert.deepStrictEqual(theme.stack('column', 'group'), { flexDirection: 'column', gap: 8 });
    });

    it('reads a tone of its own by channel and paints with any color it is given', () => {
        const theme = make({ depth: 24, tones: { brand: '#7a5af8' } });
        const brand = Option.getOrThrow(theme.tone('brand', 'text'));
        assert.isFalse(brand.equals(theme.color('accent-text')));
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
            using palette = vi.spyOn(renderer, 'getPalette').mockResolvedValue(reported('#000000', paletteSize));
            const { theme } = yield* attached(renderer, { mode: 'light' }).pipe(Effect.provideService(TerminalCapabilities.TerminalCapabilities, { canColor, canAnimate: true, canPrompt: true }));
            assert.deepStrictEqual({ asked: palette.mock.calls, mode: theme().mode, intent: theme().color('neutral-text').intent }, { asked: [[{ size: paletteSize }]], mode: 'light', intent });
        }),
    );

    it.live(
        'follows the terminal to a new background, and keeps its theme where the terminal cannot tell',
        Effect.fnUntraced(function* () {
            const renderer = yield* opened;
            vi.spyOn(renderer, 'getPalette').mockResolvedValueOnce(reported('#000000', 16)).mockResolvedValueOnce(reported('#ffffff', 16)).mockRejectedValueOnce(new Error('suspended')).mockResolvedValue(reported('#000000', 16));
            const { themes } = yield* attached(renderer);
            const seen = yield* themes.pipe(
                Stream.map(({ mode }) => mode),
                Stream.take(3),
                Stream.runCollect,
                Effect.forkChild({ startImmediately: true }),
            );
            yield* Effect.sync(() => renderer.emit(CliRenderEvents.PALETTE)).pipe(Effect.replicateEffect(3, { discard: true }));
            assert.deepStrictEqual(yield* Fiber.join(seen), ['dark', 'light', 'dark']);
            assert.include(Formatter.format(yield* TestConsole.logLines), 'terminal palette');
        }, Effect.provide(TestConsole.layer)),
    );

    it.live(
        'keeps its syntax style and measures titles by the terminal through a theme a caller sets, freeing the old style',
        Effect.fnUntraced(function* () {
            const { theme, set } = yield* attached(yield* opened);
            const previous = Option.getOrThrow(theme().syntaxStyle);
            assert.strictEqual(previous.getStyle('comment')?.italic, true);
            yield* set({ mode: 'light', measure: 60 });
            assert.deepStrictEqual([theme().mode, theme().measure], ['light', 60]);
            assert.isTrue(Option.getOrThrow(theme().syntaxStyle).getStyle('diff.minus')?.fg?.equals(theme().color('danger-text')));
            assert.strictEqual(theme().box({ title: '123/456', bottomTitle: '界界界界' }).minWidth, 12);
            assert.throws(() => {
                previous.getStyle('comment');
            });
        }),
    );

    it.live(
        'refuses a theme it cannot solve and keeps the one in use',
        Effect.fnUntraced(function* () {
            const { theme, set } = yield* attached(yield* opened, { mode: 'dark' });
            const held = theme();
            assert.strictEqual((yield* Effect.flip(set({ tones: { accent: 'not-a-color' } })))._tag, 'ColorError');
            assert.strictEqual(theme(), held);
            yield* set({ mode: 'light' });
            assert.strictEqual(theme().mode, 'light');
        }),
    );

    it.live(
        'frees its syntax style and stops listening when its scope closes',
        Effect.fnUntraced(function* () {
            const renderer = yield* opened;
            const listeners = () => renderer.listenerCount(CliRenderEvents.CAPABILITIES);
            const before = listeners();
            const { during, syntaxStyle } = yield* attached(renderer).pipe(
                Effect.tap(Effect.yieldNow),
                Effect.map(({ theme }) => ({ during: listeners(), syntaxStyle: theme().syntaxStyle })),
                Effect.scoped,
            );
            assert.deepStrictEqual([during, listeners()], [before + 1, before]);
            assert.throws(() => {
                Option.getOrThrow(syntaxStyle).getStyle('comment');
            });
        }),
    );
});
