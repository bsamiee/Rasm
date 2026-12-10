import { assert, describe, it } from '@effect/vitest';
import { CliRenderEvents, createTextAttributes, RGBA } from '@opentui/core';
import { createTestRenderer } from '@opentui/core/testing';
import { Terminal } from '@rasm/color/theme/terminal';
import { Theme } from '@rasm/tui/theme';
import { Array, Effect, Fiber, Layer, Option, Ref, Result, Schema, Stream } from 'effect';
import { AtomRegistry } from 'effect/reactivity';

// --- [OPERATIONS] ----------------------------------------------------------------------

const make = (options: Partial<Parameters<typeof Theme.of>[0]> = {}) => Result.getOrThrow(Theme.of({ terminal: Option.none(), colors: { defaultBackground: '#000000', defaultForeground: '#ffffff' }, ...options }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/tui Theme', () => {
    it.each([
        { colors: { defaultBackground: '#000000', defaultForeground: '#ffffff' }, expected: 'dark' },
        { colors: { defaultBackground: '#ffffff', defaultForeground: '#000000' }, expected: 'light' },
    ] as const)('chooses $expected from terminal background and foreground', ({ colors, expected }) => {
        const theme = make({ colors });
        assert.strictEqual(theme.mode, expected);
        assert.strictEqual(theme.canvas._tag, 'Terminal');
    });

    it('honors an explicit mode rather than the terminal-reported mode', () => {
        const theme = make({ mode: 'light' });
        assert.strictEqual(theme.mode, 'light');
        assert.strictEqual(theme.canvas._tag, 'Painted');
    });

    it.each([
        { depth: 4, minimum: 0, maximum: 15 },
        { depth: 8, minimum: 16, maximum: 255 },
    ] as const)('encodes $depth-bit role and chart colors as valid indexed terminal slots', ({ depth, minimum, maximum }) => {
        const theme = make({ terminal: Option.some(Schema.decodeSync(Terminal)({ depth })) });
        const colors = [theme.color('canvas'), theme.color('foreground'), theme.color('accent'), ...theme.series('chart')];
        colors.forEach((color) => {
            assert.strictEqual(color.intent, 'indexed');
            assert.isAtLeast(color.slot, minimum);
            assert.isAtMost(color.slot, maximum);
        });
    });

    it('uses a reported indexed palette instead of assuming stock ANSI colors', () => {
        const terminal = Schema.decodeSync(Terminal)({ depth: 4, reported: Array.replicate('#345678', 16) });
        const theme = make({ terminal: Option.some(terminal) });
        assert.deepStrictEqual(theme.color('foreground').toInts(), [52, 86, 120, 255]);
        assert.deepStrictEqual(theme.color('canvas').toInts(), [52, 86, 120, 255]);
    });

    it('emits direct RGB and distinct dark canvas and foreground at 24 bits', () => {
        const theme = make({ terminal: Option.some(Schema.decodeSync(Terminal)({ depth: 24 })) });
        assert.strictEqual(theme.color('foreground').intent, 'rgb');
        assert.deepStrictEqual(theme.color('canvas').toInts(), [0, 0, 0, 255]);
        assert.isTrue(theme.color('foreground').toInts()[0] > 128);
        assert.isFalse(theme.color('canvas').equals(theme.color('foreground')));
        assert.isTrue(Option.isSome(theme.scrim()));
    });

    it('uses terminal defaults and no scrim when color is disabled', () => {
        const theme = make();
        assert.isTrue(theme.color('foreground').equals(RGBA.defaultForeground()));
        assert.isTrue(theme.color('canvas').equals(RGBA.defaultBackground()));
        assert.isTrue(theme.series('chart').every((color) => color.equals(RGBA.defaultForeground())));
        assert.isTrue(Option.isNone(theme.scrim()));
    });

    it('keeps collapsed focus and selection cues visible without color', () => {
        const theme = make();
        assert.strictEqual(theme.frame({ focused: true }).borderStyle, 'heavy');
        assert.isUndefined(theme.frame().borderStyle);
        assert.deepStrictEqual(theme.row({ selected: true, focused: false }).text.attributes, createTextAttributes({ inverse: true }));
        assert.deepStrictEqual(theme.row({ selected: true, focused: true }).text.attributes, createTextAttributes({ inverse: true, bold: true }));
        assert.deepStrictEqual(theme.row({ selected: false, focused: true }).text.attributes, createTextAttributes({}));
    });

    it('retains colored selection as a fill when the truecolor cue is distinguishable', () => {
        const theme = make({ terminal: Option.some(Schema.decodeSync(Terminal)({ depth: 24 })) });
        const selected = theme.row({ selected: true, focused: true });
        assert.instanceOf(selected.box.backgroundColor, RGBA);
        assert.isFalse(selected.box.backgroundColor.equals(theme.color('canvas')));
        assert.strictEqual(selected.text.attributes, createTextAttributes({ bold: true }));
    });

    it.each([
        { depth: -3, ground: 'overlay' },
        { depth: 0, ground: 'overlay' },
        { depth: 1, ground: 'overlay' },
        { depth: 2, ground: 'elevated' },
        { depth: 40, ground: 'elevated' },
    ] as const)('clamps depth $depth to $ground', ({ depth, ground }) => {
        assert.strictEqual(Theme.elevation(depth), ground);
    });

    it('converts cell widths to physical-height spacing with independent horizontal and vertical bounds', () => {
        const theme = make({ aspect: 0.5 });
        assert.deepStrictEqual(theme.space('inset'), { x: 1, y: 2 });
        assert.deepStrictEqual(theme.inset('item'), { paddingX: 2, paddingY: 4 });
        assert.deepStrictEqual(theme.stack('row', 'group'), { flexDirection: 'row', gap: 4 });
        assert.deepStrictEqual(theme.stack('column', 'group'), { flexDirection: 'column', gap: 8 });
        assert.deepStrictEqual(theme.bounds({ width: 17, height: 11 }), { maxWidth: 15, maxHeight: 7 });
        assert.deepStrictEqual(theme.bounds({ width: 1, height: 2 }), { maxWidth: 0, maxHeight: 0 });
    });

    it.live(
        'rebinds syntax styles when a terminal capability changes and releases the retired native styles',
        Effect.fnUntraced(function* () {
            const { renderer } = yield* Effect.acquireRelease(
                Effect.promise(() => createTestRenderer({ width: 30, height: 10 })),
                (setup) => Effect.promise(() => setup.dispose()),
            );
            const listeners = renderer.listenerCount(CliRenderEvents.CAPABILITIES);
            const first = make();
            const next = make({ terminal: Option.some(yield* Schema.decodeEffect(Terminal)({ depth: 24 })), mode: 'light' });
            const source = yield* Ref.make(first);
            const context = yield* Layer.build(Theme.layer(renderer, Ref.get(source)).pipe(Layer.provideMerge(AtomRegistry.layer)));
            const registry = yield* Effect.service(AtomRegistry.AtomRegistry).pipe(Effect.provideContext(context));
            const initial = registry.get(Theme.atom);
            const previous = Option.getOrThrow(initial.syntax);
            assert.strictEqual(previous.getStyle('comment')?.italic, true);
            assert.isTrue(previous.getStyle('diff.minus')?.fg?.equals(RGBA.defaultForeground()));
            yield* Ref.set(source, next);
            const changed = yield* AtomRegistry.toStream(registry, Theme.atom).pipe(
                Stream.filter((theme) => theme.mode === 'light'),
                Stream.runHead,
                Effect.forkChild,
            );
            yield* Effect.yieldNow;
            assert.strictEqual(renderer.listenerCount(CliRenderEvents.CAPABILITIES), listeners + 1);
            renderer.emit(CliRenderEvents.CAPABILITIES);
            const current = Option.getOrThrow(yield* Fiber.join(changed).pipe(Effect.timeout(3000)));
            const style = Option.getOrThrow(current.syntax);
            assert.notStrictEqual(style, previous);
            assert.isTrue(style.getStyle('diff.minus')?.fg?.equals(current.color('danger')));
            assert.throws(() => {
                previous.getStyle('comment');
            });
        }),
    );
});
