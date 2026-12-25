import type { OpenTui, OpenTuiHost } from '@effect/ui-opentui';
import { TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import { parseKeypress } from '@opentui/core';
import { createTestRenderer, type TestRendererOptions } from '@opentui/core/testing';
import type { KeyLike } from '@opentui/keymap';
import { createOpenTuiKeymapHost } from '@opentui/keymap/opentui';
import { createTestKeymap } from '@opentui/keymap/testing';
import { Array, Effect, Layer, Option, Struct } from 'effect';
import { type Component, Renderer, type View } from 'effect/ui';
import { TuiHost } from '#/host';
import { keyStrokes } from '#/testing/key-strokes';
import { TuiTheme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const GRAPHEMES = new Intl.Segmenter(undefined, { granularity: 'grapheme' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const mountTui = Effect.fnUntraced(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never>(
    component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
    props: Component.PropsInput<Props, never, RP>,
    { theme, bindings, leader, renderables, clipboard, ...options }: TestRendererOptions & Omit<Parameters<typeof TuiHost.layerFromRenderer>[1], 'theme'> & { readonly theme?: Parameters<typeof TuiTheme.of>[0] } = {},
) {
    const { keymap } = yield* Effect.acquireRelease(
        Effect.sync(() => createTestKeymap({ defaultKeys: true })),
        ({ cleanup }) => Effect.sync(cleanup),
    );
    const contents = new Map<OpenTui.ClipboardSelection, string>();
    const setup = yield* Effect.acquireRelease(
        Effect.promise(() => createTestRenderer(options)),
        (opened) => Effect.promise(() => opened.dispose()),
    );
    const context = yield* Layer.build(TuiHost.layerFromRenderer(setup.renderer, { theme: Effect.fromResult(TuiTheme.of(theme)), bindings, leader, renderables, clipboard: clipboard ?? (() => TestOpenTuiEvents.makeClipboard(contents)) })).pipe(Effect.orDie);
    const settle = Effect.promise(() => setup.flush());
    const redraw = Effect.andThen(settle);
    const command = createOpenTuiKeymapHost(setup.renderer).createCommandEvent();
    const provide = Effect.provideContext(context);
    const root = yield* provide(Renderer.mount(component, props, setup.renderer.root)).pipe(Effect.tap(settle));
    return {
        root,
        setup,
        provide,
        clipboard: contents,
        frame: Effect.map(settle, () => setup.captureCharFrame()),
        spans: Effect.map(settle, () => setup.captureSpans()),
        press: (key: KeyLike) =>
            keyStrokes(keymap, key).pipe(
                Effect.flatMap(
                    Effect.forEach(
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
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { mountTui };
