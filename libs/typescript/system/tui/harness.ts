import type { OpenTuiHost } from '@effect/ui-opentui';
import { createTestRenderer, type TestRendererOptions } from '@opentui/core/testing';
import { Terminal } from '@rasm/color/terminal';
import { Effect, Layer, Option, Schema } from 'effect';
import { type Component, Renderer, type View } from 'effect/ui';
import { TuiHost } from '#/host';
import { Overlay } from '#/overlay';
import { Theme } from '#/theme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const TuiHarness = {
    mount: Effect.fnUntraced(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { theme = {}, depth, ...options }: TestRendererOptions & { readonly theme?: Omit<Parameters<typeof Theme.of>[0], 'terminal' | 'colors' | 'aspect'> | undefined; readonly depth?: (typeof Terminal.Encoded)['depth'] } = {},
    ) {
        const terminal = yield* Option.fromUndefinedOr(depth).pipe(
            Option.map((bits) => Schema.decodeEffect(Terminal)({ depth: bits })),
            Effect.transposeOption,
            Effect.orDie,
        );
        const setup = yield* Effect.acquireRelease(
            Effect.promise(() => createTestRenderer(options)),
            (opened) => Effect.promise(() => opened.dispose()),
        );
        const settle = Effect.promise(() => setup.flush());
        const context = yield* Layer.build(
            TuiHost.layer(
                setup.renderer,
                Effect.sync(() => Theme.of({ ...theme, terminal })),
            ),
        );
        const root = yield* Renderer.mount(component, props, setup.renderer.root).pipe(Effect.provideContext(context));
        yield* Renderer.mount(Overlay.Host, {}, setup.renderer.root).pipe(Effect.provideContext(context));
        yield* settle;
        return {
            root,
            setup,
            frame: Effect.andThen(
                settle,
                Effect.sync(() => setup.captureCharFrame()),
            ),
            spans: Effect.andThen(
                settle,
                Effect.sync(() => setup.captureSpans()),
            ),
            press: (...stroke: Parameters<typeof setup.mockInput.pressKey>) =>
                Effect.andThen(
                    Effect.sync(() => setup.mockInput.pressKey(...stroke)),
                    settle,
                ),
            type: (text: string) =>
                Effect.andThen(
                    Effect.promise(() => setup.mockInput.typeText(text)),
                    settle,
                ),
            paste: (text: string) =>
                Effect.andThen(
                    Effect.promise(() => setup.mockInput.pasteBracketedText(text)),
                    settle,
                ),
            click: (x: number, y: number) =>
                Effect.andThen(
                    Effect.promise(() => setup.mockMouse.click(x, y)),
                    settle,
                ),
            resize: (width: number, height: number) =>
                Effect.andThen(
                    Effect.sync(() => setup.resize(width, height)),
                    settle,
                ),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHarness };
