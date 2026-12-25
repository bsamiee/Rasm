import type { ApiContentBlock, EngineInterface, ToolCallResult, ToolSpec } from 'claude-code';
import { Array, Cause, Context, Effect, Function, HashSet, Layer, ManagedRuntime, MutableRef, Option, PubSub, Record, Ref, type Scope, Stream, Struct, SubscriptionRef } from 'effect';
import { type Prompt, Tool } from 'effect/ai';
import type { ModError } from '#/errors';
import { Dispatch } from '#/host/dispatch';
import { makeEngine } from '#/host/engine';
import { hostServices } from '#/host/services';
import { makeStore } from '#/host/store';
import { toSource } from '#/host/to-source';
import { makeUi } from '#/host/ui';
import type { Failure, Mod, Provided } from '#/mod';
import { CurrentToolCall } from '#/session/current-tool-call';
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
const toContentBlock = (part: Prompt.ToolModelOutputPart): ApiContentBlock => (part.type === 'text' ? { type: 'text', text: part.text } : { type: 'image', source: toSource(part) });

function startRuntime<A, S>($: EngineInterface, mod: Mod<A, S>): ManagedRuntime.ManagedRuntime<A | Dispatch | Provided, Failure> {
    return Option.getOrElse(MutableRef.get(mod.runtime), () => {
        const { agents = {}, commands = {}, layer, toolkit } = mod.declared;
        const tools = toolkit?.tools ?? {};
        const services = Effect.gen(function* () {
            const ui = yield* makeUi<S, A | Provided>($, { render: mod.declared.render, theme: mod.theme });
            const engine = yield* makeEngine($, { commands, tools: Record.map(tools, toToolSpec), agents: Record.map(agents, Struct.omit(['isOffered'])), log: ui.service.log });
            const host = yield* Effect.map(Effect.context<Layer.Success<ReturnType<typeof hostServices>>>(), (platform) => Context.mergeAll(platform, Engine.context(engine.service), Store.context(makeStore($)), Ui.context(ui.service)));
            const built = yield* Layer.build(Layer.provideMerge(layer, Layer.succeedContext(host)));
            const dispatch = Effect.gen(function* () {
                const [context, handled, renderer] = yield* Effect.all([Effect.context<A | Provided>(), toolkit ?? Effect.undefined, ui.renderer]);
                const names = new Map(Record.toEntries(engine.service.plugin.tools).map(([key, name]) => [name, key]));
                const hidden = new Set(Record.keys(agents).flatMap((key) => (agents[key]?.isOffered === false ? Array.fromNullishOr(engine.service.plugin.agents[key]) : [])));
                return Dispatch.of({
                    ...renderer,
                    cleared: SubscriptionRef.set(engine.running, HashSet.empty()),
                    started: ({ agentId }) => SubscriptionRef.update(engine.running, HashSet.add(agentId)),
                    ended: (turn) => Effect.andThen(SubscriptionRef.update(engine.running, HashSet.remove(turn.agentId)), PubSub.publish(engine.completions, turn)),
                    isPrivateAgent: (agent) => hidden.has(agent),
                    runTool: (e, proceed): Effect.Effect<ToolCallResult, ModError> => {
                        const key = names.get(e.tool);
                        return key === undefined || handled === undefined
                            ? proceed(e)
                            : Effect.gen(function* () {
                                  const { tool_use_id, agentId } = e;
                                  const extra = yield* Ref.make<Parameters<CurrentToolCall['Service']['extend']>[0]>({});
                                  const { encodedResult, modelOutput } = yield* handled.handle(key, Struct.omit(e, ['tool', 'tool_use_id', 'agentId', 'requestMeta']), tool_use_id).pipe(
                                      Effect.flatMap(Stream.runLast),
                                      Effect.flatMap(Effect.fromOption),
                                      Effect.updateContext((caller: Context.Context<never>) => Context.mergeAll(caller, context, CurrentToolCall.context({ tool_use_id, ...(agentId !== undefined && { agentId }), extend: (more) => Ref.update(extra, (held) => ({ ...held, ...more })) }))),
                                  );
                                  return { ...(yield* Ref.get(extra)), result: encodedResult, ...(modelOutput !== undefined && { content: modelOutput.map(toContentBlock) }) };
                              }).pipe(Effect.catchCause((cause) => Effect.as(Effect.logWarning('tool failed', cause).pipe(Effect.annotateLogs({ tool: key })), { deny: Cause.prettyErrors(cause).map(Struct.get('message')).join('; ') })));
                    },
                });
            });
            return Context.add(built, Dispatch, yield* Effect.updateContext(dispatch, (scope: Context.Context<Scope.Scope>) => Context.merge(scope, built)));
        });
        const runtime = ManagedRuntime.make(Layer.provideMerge(Layer.effectContext(services), hostServices($, MutableRef.get(mod.options))));
        MutableRef.set(mod.runtime, Option.some(runtime));
        runtime
            .context()
            .catch(() => {
                MutableRef.compareAndSet(mod.runtime, Option.some(runtime), Option.none());
                return runtime.dispose();
            })
            .catch(Function.constVoid);
        return runtime;
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { startRuntime };
