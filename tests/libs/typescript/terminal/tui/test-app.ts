import type { OpenTuiHost } from '@effect/ui-opentui';
import { OpenTuiPlay, TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import { createTestRenderer } from '@opentui/core/testing';
import { createTestKeymap } from '@opentui/keymap/testing';
import { TuiHost } from '@rasm/tui/host';
import { TuiOverlay } from '@rasm/tui/overlay';
import { TuiTheme } from '@rasm/tui/theme';
import { Array, Chunk, Context, Effect, Layer, MutableRef, Option, Record, Result } from 'effect';
import { type Component, Renderer, type View } from 'effect/ui';
import { type Play, TestHost } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, theme: { depth: 24 } } as const;

const SEQUENCES: Record.ReadonlyRecord<string, string> = { up: 'ARROW_UP', down: 'ARROW_DOWN', left: 'ARROW_LEFT', right: 'ARROW_RIGHT', space: ' ', pageup: '\u001B[5~', pagedown: '\u001B[6~', kpenter: '\u001B[57414u' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const strokes = Effect.acquireRelease(
    Effect.sync(() => createTestKeymap({ defaultKeys: true })),
    (opened) => Effect.sync(() => opened.cleanup()),
).pipe(
    Effect.map(
        ({ keymap }) =>
            (keys: string) =>
                keys.split(' ').flatMap((key) => keymap.parseKeySequence(key).map(({ stroke }) => stroke)),
    ),
);

const actions = <R>(context: Context.Context<R>) => {
    const provide = Effect.provideContext(context);
    return { provide, fork: <A, E, Services>(operation: Effect.Effect<A, E, Services>) => provide(Effect.forkChild(operation, { startImmediately: true })) };
};

const TestApp = {
    headless: Effect.fnUntraced(function* <Model, Msg, Events, Props, R>(start: Effect.Effect<OpenTuiPlay.OpenTuiPlay<Model, Msg, Events, Props>, Play.StepError, R>, options: Parameters<typeof TuiHost.layerHeadless>[0] = {}) {
        const context = yield* TuiHost.layerHeadless({ ...STAGE, ...options }).pipe(Layer.provideMerge(TestOpenTuiEvents.layer), Layer.provideMerge(TestHost.layer()), Layer.build, Effect.orDie);
        const app = actions(context);
        const root = yield* app.provide(start);
        const overlay = yield* app.provide(OpenTuiPlay.make(TuiOverlay.Root, {}));
        const parse = yield* strokes;
        return { root, overlay, ...app, events: Context.get(context, TestOpenTuiEvents.TestOpenTuiEvents), press: (keys: string) => Effect.forEach(parse(keys), ({ name, ...modifiers }) => root.pressKey(name, modifiers), { discard: true }) };
    }),

    rendered: Effect.fnUntraced(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { width = STAGE.width, height = STAGE.height, theme = STAGE.theme, ...options }: Omit<NonNullable<Parameters<typeof TuiHost.layerRenderer>[1]>, 'theme'> & { readonly width?: number; readonly height?: number; readonly theme?: Parameters<typeof TuiTheme.of>[0] } = {},
    ) {
        const setup = yield* Effect.acquireRelease(
            Effect.promise(() => createTestRenderer({ width, height, kittyKeyboard: true, targetFps: 1000, maxFps: 1000 })),
            (opened) => Effect.promise(() => opened.dispose()),
        );
        const clipboard: Parameters<typeof TestOpenTuiEvents.makeClipboard>[0] & {} = new Map();
        const events = MutableRef.make(Chunk.empty<Events>());
        const context = yield* Layer.build(TuiHost.layerRenderer(setup.renderer, { clipboard: () => TestOpenTuiEvents.makeClipboard(clipboard), ...options, theme: Result.getOrThrow(TuiTheme.of(theme)) })).pipe(Effect.orDie);
        const app = actions(context);
        const parse = yield* strokes;
        const settle = Effect.promise(() => setup.flush());
        const act = (step: () => unknown) => Effect.promise(() => Promise.try(step)).pipe(Effect.andThen(settle));
        const rows = Effect.map(settle, () =>
            setup
                .captureCharFrame()
                .split('\n')
                .map((row) => row.trimEnd()),
        );
        const find = (text: string) => Effect.map(rows, (currentRows) => currentRows.flatMap((row, y) => Array.filter([{ x: row.indexOf(text), y }], ({ x }) => x >= 0)));
        const root = yield* app.provide(
            Renderer.mount(component, props, setup.renderer.root, {
                onEmit: (event) => {
                    MutableRef.update(events, Chunk.append(event));
                },
            }),
        );
        yield* settle;
        return {
            root,
            setup,
            ...app,
            act,
            rows,
            find,
            frame: Effect.map(rows, (currentRows) => currentRows.join('\n').trimEnd()),
            emitted: () => Chunk.toReadonlyArray(MutableRef.get(events)),
            copied: () => clipboard.get('clipboard'),
            type: (text: string) => act(() => setup.mockInput.typeText(text)),
            press: (keys: string) =>
                Effect.forEach(
                    parse(keys),
                    ({ name, ...modifiers }) =>
                        act(() =>
                            setup.mockInput.pressKey(
                                Option.getOrElse(Record.get(SEQUENCES, name), () => (name.length === 1 ? name : name.toUpperCase())),
                                modifiers,
                            ),
                        ),
                    { discard: true },
                ),
            click: (text: string, button?: Parameters<typeof setup.mockMouse.click>[2]) =>
                find(text).pipe(
                    Effect.flatMap((places) => Effect.fromOption(Array.head(places))),
                    Effect.orDie,
                    Effect.flatMap(({ x, y }) => act(() => setup.mockMouse.click(x, y, button))),
                ),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TestApp };
