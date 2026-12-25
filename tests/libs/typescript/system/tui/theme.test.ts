import { assert, describe, it } from '@effect/vitest';
import { CliRenderEvents, createTextAttributes, RGBA } from '@opentui/core';
import { createTestRenderer, setRendererCapabilities } from '@opentui/core/testing';
import { Terminal } from '@rasm/color/theme/terminal';
import { Theme } from '@rasm/tui/theme';
import { Array, Effect, Fiber, Layer, Number, Option, Ref, Result, Schema, Stream } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { AtomRegistry } from 'effect/reactivity';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const make = (options: Partial<Parameters<typeof Theme.of>[0]> = {}) => Result.getOrThrow(Theme.of({ terminal: Option.none(), colors: { defaultBackground: '#000000', defaultForeground: '#ffffff' }, ...options }));

const colored = (terminal: typeof Terminal.Encoded, options: Parameters<typeof make>[0] = {}) => make({ ...options, terminal: Option.some(Schema.decodeSync(Terminal)(terminal)) });

const opened = Effect.acquireRelease(
    Effect.promise(() => createTestRenderer({ width: 30, height: 10 })),
    (setup) => Effect.promise(() => setup.dispose()),
).pipe(Effect.map(({ renderer }) => renderer));

// --- [TESTS] ---------------------------------------------------------------------------

describe(Theme, () => {
    it.each([
        { name: 'follows a light terminal', options: { colors: { defaultBackground: '#ffffff', defaultForeground: '#000000' } }, mode: 'light', canvas: 'Terminal' },
        { name: 'follows a dark terminal', options: {}, mode: 'dark', canvas: 'Terminal' },
        { name: 'paints a light canvas over a dark terminal on request', options: { mode: 'light' }, mode: 'light', canvas: 'Painted' },
        { name: 'paints a canvas that differs from the terminal', options: { canvas: { dark: '#18202c' } }, mode: 'dark', canvas: 'Painted' },
    ] as const)('$name', ({ options, mode, canvas }) => {
        const theme = make(options);
        assert.deepStrictEqual({ mode: theme.mode, canvas: theme.canvas._tag }, { mode, canvas });
    });

    it('refuses a tone that is not a color', () => {
        const refusal = Result.getFailure(Theme.of({ terminal: Option.none(), tones: { accent: 'not-a-color' } }));
        assert.deepStrictEqual(
            Option.map(refusal, ({ _tag }) => _tag),
            Option.some('ColorError'),
        );
    });

    it('stays within the sixteen slots of a 4-bit terminal', () => {
        const theme = colored({ depth: 4 });
        const colors = [theme.color('canvas'), theme.color('neutral-text'), theme.color('accent-fill'), ...theme.series('categorical')];
        assert.deepStrictEqual(
            colors.map(({ intent, slot }) => ({ intent, stock: Number.between(slot, { minimum: 0, maximum: 15 }) })),
            colors.map(() => ({ intent: 'indexed', stock: true })),
        );
    });

    it('chooses separate reported palette slots for the text and canvas', () => {
        const theme = colored({ depth: 4, reported: Array.replicate('#080808', 16).with(3, '#fafafa').with(11, '#000000') });
        assert.deepStrictEqual(
            [theme.color('neutral-text'), theme.color('canvas')].map((color) => [color.slot, color.toInts()]),
            [
                [3, [250, 250, 250, 255]],
                [11, [0, 0, 0, 255]],
            ],
        );
    });

    it('writes direct RGB over a scrim at 24 bits', () => {
        const theme = colored({ depth: 24 });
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

    it('marks focus, danger, and selection by shape where color is missing', () => {
        const theme = make();
        assert.strictEqual(theme.frame({ focused: true }).borderStyle, 'heavy');
        assert.strictEqual(theme.frame({ border: 'danger-border' }).borderStyle, 'heavy');
        assert.isUndefined(theme.frame().borderStyle);
        assert.deepStrictEqual(theme.row({ selected: true, focused: false }).text.attributes, createTextAttributes({ inverse: true }));
        assert.deepStrictEqual(theme.row({ selected: true, focused: true }).text.attributes, createTextAttributes({ inverse: true, bold: true }));
        assert.deepStrictEqual(theme.row({ selected: false, focused: true }).text.attributes, createTextAttributes({}));
    });

    it('fills a selected row where its color stands out from the canvas', () => {
        const theme = colored({ depth: 24 });
        const selected = theme.row({ selected: true, focused: true });
        assert.instanceOf(selected.box.backgroundColor, RGBA);
        assert.isFalse(selected.box.backgroundColor.equals(theme.color('canvas')));
        assert.strictEqual(selected.text.attributes, createTextAttributes({ bold: true }));
    });

    it('raises a field one ground above its own, up to the highest', () => {
        const theme = colored({ depth: 24 });
        const canvas = theme.field('canvas').backgroundColor;
        const elevated = theme.field('elevated').backgroundColor;
        assert.instanceOf(canvas, RGBA);
        assert.isTrue(canvas.equals(theme.color('surface', 'canvas')));
        assert.instanceOf(elevated, RGBA);
        assert.isTrue(elevated.equals(theme.color('elevated', 'elevated')));
    });

    it.each([
        { depth: 0, ground: 'overlay' },
        { depth: 1, ground: 'overlay' },
        { depth: 2, ground: 'elevated' },
        { depth: 40, ground: 'elevated' },
    ] as const)('raises depth $depth to $ground', ({ depth, ground }) => {
        assert.strictEqual(Theme.elevation(depth), ground);
    });

    it('spaces rows by the aspect of a cell and never bounds below zero', () => {
        const theme = make({ aspect: 0.5 });
        assert.deepStrictEqual(theme.space('inset'), { x: 1, y: 2 });
        assert.deepStrictEqual(theme.inset('item'), { paddingX: 2, paddingY: 4 });
        assert.deepStrictEqual(theme.stack('row', 'group'), { flexDirection: 'row', gap: 4 });
        assert.deepStrictEqual(theme.stack('column', 'group'), { flexDirection: 'column', gap: 8 });
        assert.deepStrictEqual(theme.bounds({ width: 17, height: 11 }), { maxWidth: 15, maxHeight: 7 });
        assert.deepStrictEqual(theme.bounds({ width: 1, height: 2 }), { maxWidth: 0, maxHeight: 0 });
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
            using palette = vi
                .spyOn(renderer, 'getPalette')
                .mockResolvedValue({ palette: Array.replicate('#345678', paletteSize), defaultForeground: '#ffffff', defaultBackground: '#000000', cursorColor: null, mouseForeground: null, mouseBackground: null, tekForeground: null, tekBackground: null, highlightBackground: null, highlightForeground: null });
            const detected = yield* Theme.detect(renderer, { mode: 'light' }).pipe(Effect.provideService(TerminalCapabilities.TerminalCapabilities, { canColor, canAnimate: true, canPrompt: true }));
            assert.deepStrictEqual({ asked: palette.mock.calls, mode: detected.mode, intent: detected.color('neutral-text').intent }, { asked: [[{ size: paletteSize }]], mode: 'light', intent });
        }),
    );

    it.live(
        'widens a frame for the title occupying more cells',
        Effect.fnUntraced(function* () {
            const registry = yield* AtomRegistry.AtomRegistry;
            yield* Layer.build(Theme.layer(yield* opened, Effect.succeed(make())));
            const theme = registry.get(Theme.atom);
            assert.strictEqual(theme.frame({ title: '123/456', bottomTitle: '界界界界' }).minWidth, 12);
            assert.isUndefined(theme.frame().minWidth);
        }, Effect.provide(AtomRegistry.layer)),
    );

    it.live(
        'replaces and frees its syntax style when the terminal reports new capabilities',
        Effect.fnUntraced(function* () {
            const renderer = yield* opened;
            const registry = yield* AtomRegistry.AtomRegistry;
            const source = yield* Ref.make(make());
            yield* Layer.build(Theme.layer(renderer, Ref.get(source)));
            const previous = Option.getOrThrow(registry.get(Theme.atom).syntax);
            assert.strictEqual(previous.getStyle('comment')?.italic, true);
            assert.isTrue(previous.getStyle('diff.minus')?.fg?.equals(RGBA.defaultForeground()));
            yield* Ref.set(source, colored({ depth: 24 }, { mode: 'light' }));
            const changed = yield* AtomRegistry.toStream(registry, Theme.atom).pipe(
                Stream.filter(({ mode }) => mode === 'light'),
                Stream.runHead,
                Effect.forkChild,
            );
            yield* Effect.yieldNow;
            renderer.emit(CliRenderEvents.CAPABILITIES);
            const current = Option.getOrThrow(yield* Fiber.join(changed));
            assert.isTrue(Option.getOrThrow(current.syntax).getStyle('diff.minus')?.fg?.equals(current.color('danger-text')));
            assert.throws(() => {
                previous.getStyle('comment');
            });
        }, Effect.provide(AtomRegistry.layer)),
    );

    it.live(
        'frees its syntax style and stops listening when its scope closes',
        Effect.fnUntraced(function* () {
            const renderer = yield* opened;
            const registry = yield* AtomRegistry.AtomRegistry;
            const listeners = () => renderer.listenerCount(CliRenderEvents.CAPABILITIES);
            const before = listeners();
            const { attached, syntax } = yield* Layer.build(Theme.layer(renderer, Effect.succeed(make()))).pipe(
                Effect.andThen(Effect.yieldNow),
                Effect.map(() => ({ attached: listeners(), syntax: registry.get(Theme.atom).syntax })),
                Effect.scoped,
            );
            assert.deepStrictEqual([attached, listeners()], [before + 1, before]);
            assert.throws(() => {
                Option.getOrThrow(syntax).getStyle('comment');
            });
        }, Effect.provide(AtomRegistry.layer)),
    );
});
