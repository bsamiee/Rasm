import type { EngineInterface, Next, ToolSpec } from 'claude-code';
import { Cause, Context, Effect, Function, Layer, ManagedRuntime, MutableRef, Option, Record, type Scope, Struct } from 'effect';
import { Tool } from 'effect/ai';
import { Dispatch } from '#/host/dispatch';
import { makeCalls } from '#/host/make-calls';
import { hostServices } from '#/host/services';
import { SessionState } from '#/host/session-state';
import type { Mod } from '#/mod';
import { Engine } from '#/session/engine';
import { Store } from '#/session/store';
import { Ui } from '#/session/ui';

// --- [OPERATIONS] ----------------------------------------------------------------------

const toToolSpec = (tool: Tool.Any, name: string): Omit<ToolSpec, 'name'> => {
    const { annotations } = tool;
    const title = Context.getOrUndefined(annotations, Tool.Title);
    const isDeferred = Context.getOrUndefined(annotations, Tool.DeferLoading);
    return {
        ...Context.getOrUndefined(annotations, Tool.Meta),
        description: Tool.getDescription(tool) ?? name,
        inputSchema: Tool.getJsonSchema(tool),
        ...(title !== undefined && { title }),
        ...(isDeferred !== undefined && { isDeferred }),
        ...(Context.getOrUndefined(annotations, Tool.Readonly) === true && { isReadOnly: true }),
        ...(Context.getOrUndefined(annotations, Tool.Destructive) === true && { isDestructive: true }),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

function startRuntime<A, S>($: EngineInterface, mod: Mod<A, S>) {
    const runtime = Option.getOrElse(MutableRef.get(mod.runtime), (): ManagedRuntime.ManagedRuntime<Dispatch | Mod<A, S>['Services'] | SessionState, object> => {
        const { agents = {}, commands = {}, layer, render, toolkit } = mod.declared;
        const calls = makeCalls($);
        const host = Layer.merge(Store.layer, Ui.layer(Record.map(render?.Pane ?? {}, Struct.omit(['beforeClose', 'draw'])))).pipe(
            Layer.provideMerge(Layer.effect(Engine, Engine.make(calls, { tools: Record.map(toolkit?.tools ?? {}, toToolSpec), commands: Record.map(commands, Struct.omit(['run'])), agents: Record.map(agents, Struct.omit(['isOffered'])) }))),
            Layer.provideMerge(SessionState.layer),
            Layer.provideMerge(hostServices(calls, MutableRef.get(mod.options))),
        );
        const services = Effect.gen(function* () {
            const modContext = yield* Layer.build(layer);
            const dispatch = yield* Effect.updateContext(Dispatch.make(mod.declared), (hostContext: Context.Context<Mod<never>['Services'] | Scope.Scope | SessionState>) => Context.merge(hostContext, modContext));
            return Context.add(modContext, Dispatch, dispatch);
        });
        const managed = services.pipe(Layer.effectContext, Layer.provideMerge(host), ManagedRuntime.make);
        MutableRef.set(mod.runtime, Option.some(managed));
        managed
            .context()
            .catch(() => {
                MutableRef.compareAndSet(mod.runtime, Option.some(managed), Option.none());
                return managed.dispose();
            })
            .catch(Function.constVoid);
        return managed;
    });
    return <X, E>({ event, signal }: Partial<Pick<Next, 'signal'>> & Pick<Next, 'event'>, effect: Effect.Effect<X, E, Dispatch | Mod<A, S>['Services'] | SessionState>): Promise<X> =>
        runtime
            .runPromise(
                Effect.tapCause(effect, (cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Effect.logWarning('hook failed', cause).pipe(Effect.annotateLogs({ event })))),
                { signal },
            )
            .catch((error: unknown) => {
                signal?.throwIfAborted();
                throw error;
            });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { startRuntime };
