import type { OpenTui, OpenTuiHost } from '@effect/ui-opentui';
import { OpenTuiPlay, TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import { parseKeypress } from '@opentui/core';
import { createTestRenderer, type TestRendererOptions } from '@opentui/core/testing';
import type { KeyLike, Keymap } from '@opentui/keymap';
import { createOpenTuiKeymapHost } from '@opentui/keymap/opentui';
import { createTestKeymap } from '@opentui/keymap/testing';
import { Terminal } from '@rasm/color/theme/terminal';
import { Array, Cause, Context, Effect, Formatter, Function, Layer, Option, Schema, Struct } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { type Component, Renderer, type View } from 'effect/ui';
import { type Case, type Play, TestHost } from 'effect/ui/testing';
import { TuiHost } from '#/host';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { Theme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Session = Pick<NonNullable<Parameters<typeof TuiHost.layer>[2]>, 'actions'> & { readonly theme?: NonNullable<Parameters<typeof Theme.detect>[1]> | undefined; readonly depth?: (typeof Terminal.Encoded)['depth'] | undefined; readonly colors?: Parameters<typeof Theme.of>[0]['colors'] };

type Stage = Session & { readonly width: number; readonly height: number } & NonNullable<Parameters<typeof TestHost.layer>[0]>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const GRAPHEMES = new Intl.Segmenter(undefined, { granularity: 'grapheme' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeTerminal = Schema.decodeEffect(Terminal);

const themed = ({ theme, depth, colors }: Session) =>
    Option.fromUndefinedOr(depth).pipe(
        Option.map((bits) => decodeTerminal({ depth: bits })),
        Effect.transposeOption,
        Effect.flatMap((terminal) => Effect.fromResult(Theme.of({ ...theme, colors, terminal }))),
        Effect.orDie,
    );

const keymap = Effect.acquireRelease(
    Effect.sync(() => createTestKeymap({ defaultKeys: true })),
    ({ cleanup }) => Effect.sync(cleanup),
);

const strokesOf = (parser: Pick<Keymap<object>, 'parseKeySequence'>, key: KeyLike) =>
    Option.liftThrowable(() => parser.parseKeySequence(key))().pipe(
        Option.filter(Array.isReadonlyArrayNonEmpty),
        Effect.fromOption(() => new Cause.IllegalArgumentError(`${Formatter.format(key)} parses to no key stroke`)),
        Effect.map(Array.map(Struct.get('stroke'))),
        Effect.orDie,
    );

const stage = Effect.fnUntraced(function* <Model, Msg, Events, Props, R>(start: Effect.Effect<OpenTuiPlay.OpenTuiPlay<Model, Msg, Events, Props>, Play.StepError, R>, { width, height, theme, depth, colors, actions, ...scheduler }: Stage) {
    const live = yield* keymap;
    const context = yield* Layer.build(
        Layer.mergeAll(
            Layer.effect(Overlay, Overlay.make({ size: { width, height }, focused: Function.constNull })),
            themed({ theme, depth, colors }).pipe(
                Effect.flatMap((value) => AtomRegistry.AtomRegistry.useSync((registry) => registry.set(Theme.atom, value))),
                Layer.effectDiscard,
            ),
        ).pipe(Layer.provideMerge(Layer.effect(KeyMap, KeyMap.make({ keymap: live.keymap, typing: { get: Function.constFalse, subscribe: () => Function.constVoid }, actions }))), Layer.provideMerge(Layer.mergeAll(TestOpenTuiEvents.layer, AtomRegistry.layer)), Layer.provideMerge(TestHost.layer(scheduler))),
    );
    const host = Context.get(context, TestOpenTuiEvents.TestOpenTuiHost);
    host.rect({ x: 0, y: 0, width, height });
    const provide = Effect.provideContext(context);
    const root = yield* provide(start);
    const overlay = yield* provide(OpenTuiPlay.make(Overlay.Host, {}));
    const settle = provide(TestHost.settle);
    return {
        root,
        overlay,
        events: Context.get(context, TestOpenTuiEvents.TestOpenTuiEvents),
        host,
        type: root.type,
        press: (key: KeyLike) => strokesOf(live.keymap, key).pipe(Effect.flatMap((strokes) => Effect.forEach(strokes, (stroke) => Effect.suspend(() => (live.host.press(stroke.name, stroke).defaultPrevented ? settle : root.pressKey(stroke.name, Struct.pick(stroke, ['ctrl', 'shift', 'meta'])))), { discard: true }))),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TuiHarness = {
    mount: Effect.fnUntraced(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { theme, depth, colors, actions, renderables, clipboard, ...options }: TestRendererOptions & NonNullable<Parameters<typeof TuiHost.layer>[2]> & Session = {},
    ) {
        const contents = new Map<OpenTui.ClipboardSelection, string>();
        const parser = yield* Effect.map(keymap, Struct.get('keymap'));
        const setup = yield* Effect.acquireRelease(
            Effect.promise(() => createTestRenderer(options)),
            (opened) => Effect.promise(() => opened.dispose()),
        );
        const settle = Effect.promise(() => setup.flush());
        const context = yield* Layer.build(TuiHost.layer(setup.renderer, themed({ theme, depth, colors }), { actions, renderables, clipboard: clipboard ?? (() => TestOpenTuiEvents.makeClipboard(contents)) }));
        const provide = Effect.provideContext(context);
        const root = yield* provide(Renderer.mount(component, props, setup.renderer.root));
        yield* provide(Renderer.mount(Overlay.Host, {}, setup.renderer.root));
        yield* settle;
        const redraw = Effect.andThen(settle);
        const command = createOpenTuiKeymapHost(setup.renderer).createCommandEvent();
        return {
            root,
            setup,
            clipboard: contents,
            frame: Effect.map(settle, () => setup.captureCharFrame()),
            spans: Effect.map(settle, () => setup.captureSpans()),
            press: (key: KeyLike) =>
                strokesOf(parser, key).pipe(
                    Effect.flatMap((strokes) =>
                        Effect.forEach(
                            strokes,
                            (stroke) =>
                                Effect.sync(() =>
                                    setup.renderer.keyInput.processParsedKey({
                                        ...Option.fromNullishOr(parseKeypress(stroke.name)).pipe(
                                            Option.filter(({ name }) => name === stroke.name),
                                            Option.getOrElse(() => command),
                                        ),
                                        ...stroke,
                                    }),
                                ),
                            { discard: true },
                        ),
                    ),
                    redraw,
                ),
            type: (text: string) => redraw(Effect.promise(() => setup.mockInput.pressKeys(Array.fromIterable(GRAPHEMES.segment(text)).map(Struct.get('segment'))))),
            paste: (text: string) => redraw(Effect.promise(() => setup.mockInput.pasteBracketedText(text))),
            click: (x: number, y: number) => redraw(Effect.promise(() => setup.mockMouse.click(x, y))),
            resize: (width: number, height: number) => redraw(Effect.sync(() => setup.resize(width, height))),
        };
    }),
    play: <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never>(component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>, props: Component.PropsInput<Props, never, RP>, options: Stage) => stage(OpenTuiPlay.make(component, props), options),
    fromCase: <C extends Case.AnyComponent, R>(testCase: Case.Case<C, R>, options: Stage) => stage(OpenTuiPlay.fromCase(testCase), options),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHarness };
