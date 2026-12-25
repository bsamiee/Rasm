import type { OpenTuiHost } from '@effect/ui-opentui';
import { createTestRenderer } from '@opentui/core/testing';
import { TuiHost } from '@rasm/tui/host';
import { TuiTheme } from '@rasm/tui/theme';
import { Effect, Layer, Result } from 'effect';
import { type Component, Renderer, type View } from 'effect/ui';
import { keyStroke } from '#/key-stroke';

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderedApp = <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never>(
    component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
    props: Component.PropsInput<Props, never, RP>,
    { width, height, theme, ...options }: Omit<NonNullable<Parameters<typeof TuiHost.layerRenderer>[1]>, 'theme'> & { readonly width: number; readonly height: number; readonly theme?: Parameters<typeof TuiTheme.of>[0] },
) =>
    Effect.acquireRelease(
        Effect.promise(() => createTestRenderer({ width, height, kittyKeyboard: true })),
        (opened) => Effect.promise(() => opened.dispose()),
    ).pipe(
        Effect.flatMap(
            Effect.fnUntraced(function* (setup) {
                const context = yield* Layer.build(TuiHost.layerRenderer(setup.renderer, { ...options, theme: Result.getOrThrow(TuiTheme.of(theme)) })).pipe(Effect.orDie);
                const provide = Effect.provideContext(context);
                const settle = Effect.promise(() => setup.flush());
                const root = yield* provide(Renderer.mount(component, props, setup.renderer.root)).pipe(Effect.tap(settle));
                const act = (step: () => unknown) => Effect.promise(() => Promise.try(step)).pipe(Effect.andThen(settle));
                return {
                    root,
                    setup,
                    provide,
                    act,
                    frame: Effect.map(settle, () => setup.captureCharFrame()),
                    press: (key: string) => {
                        const { name, modifiers } = keyStroke(key);
                        return act(() => setup.mockInput.pressKey(name.length === 1 ? name : name.toUpperCase(), modifiers));
                    },
                };
            }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { renderedApp };
