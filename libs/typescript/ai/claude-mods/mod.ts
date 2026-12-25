import type { Args, CommandSpec, EngineInterface, EventResult, Frozen, PaneOpenArgs, PluginOptions, RenderComponent, RenderElement, RenderInput, RenderPropsOf, ThemeScene, UiPointerInput } from 'claude-code';
import { type Effect, type Layer, type ManagedRuntime, MutableRef, Option, type Record, type Schema, type Stream } from 'effect';
import type { Tool, Toolkit } from 'effect/ai';
import type { ModError } from '#/errors';
import type { Dispatch } from '#/host/dispatch';
import type { hostServices } from '#/host/services';
import type { SessionState } from '#/host/session-state';
import type { CurrentToolCall } from '#/session/current-tool-call';
import type { ModElement } from '#/session/element';
import type { Engine } from '#/session/engine';
import type { Store } from '#/session/store';
import type { Ui } from '#/session/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type ModServices = Layer.Success<ReturnType<typeof hostServices>> | Engine | Store | Ui;
type Draw<C extends RenderComponent, S, R> = (e: Frozen<RenderInput<C>>, state: S, next: (rewrite?: Partial<Frozen<RenderPropsOf[C]>>) => Effect.Effect<RenderElement, ModError>) => Effect.Effect<ModElement<R> | RenderElement, object, R>;

type Declaration<A, S, R> = {
    readonly layer: Layer.Layer<A, object, ModServices>;
    readonly toolkit?: Toolkit.Any & Effect.Effect<{ handle(name: string, params: Schema.Json, toolCallId?: string): Effect.Effect<Stream.Stream<Omit<Tool.HandlerResult<Tool.Any>, 'result'>, object | string, R | CurrentToolCall>, object | string, R | CurrentToolCall> }, never, R>;
    readonly agents?: Record.ReadonlyRecord<string, Omit<Parameters<EngineInterface['agent']['register']>[0], 'name'> & { readonly isOffered?: boolean }>;
    readonly commands?: Record.ReadonlyRecord<string, Omit<CommandSpec, 'name'> & { readonly run?: (e: Frozen<Args<'command.run'>>) => Effect.Effect<EventResult<'command.run'>, object, R> }>;
    readonly render?: { readonly [C in Exclude<RenderComponent, 'Backdrop' | 'Pane'>]?: Draw<C, S, R> } & {
        readonly state: Stream.Stream<S, object, R>;
        readonly Backdrop?: Record.ReadonlyRecord<ThemeScene['scene'], { readonly draw: Draw<'Backdrop', S, R>; readonly pointer?: (e: Frozen<UiPointerInput>, state: S) => Effect.Effect<unknown, object, R> }>;
        readonly Pane?: Record.ReadonlyRecord<PaneOpenArgs['id'], Omit<PaneOpenArgs, 'id'> & { readonly draw: Draw<'Pane', S, R>; readonly beforeClose?: Effect.Effect<boolean, object, R> }>;
    };
};

class Mod<A, S = never> {
    declare readonly Services: A | ModServices;
    readonly declared: Declaration<A, S, NoInfer<A> | ModServices>;
    readonly options = MutableRef.make<PluginOptions>({});
    readonly runtime = MutableRef.make(Option.none<ManagedRuntime.ManagedRuntime<A | Dispatch | SessionState | ModServices, object>>());

    constructor(declared: Declaration<A, S, NoInfer<A> | ModServices>) {
        this.declared = declared;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mod };
