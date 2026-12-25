import type { CommandSpec, EngineInterface, Frozen, PluginOptions, ThemeSetArgs } from 'claude-code';
import { Effect, type Layer, type ManagedRuntime, MutableRef, Option, type Record, type Schema, type Stream } from 'effect';
import type { Tool, Toolkit } from 'effect/ai';
import type { Dispatch } from '#/host/dispatch';
import type { hostServices } from '#/host/services';
import type { CurrentToolCall } from '#/session/current-tool-call';
import type { Engine } from '#/session/engine';
import type { Render } from '#/session/render';
import type { Store } from '#/session/store';
import type { Ui } from '#/session/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = Error | { readonly _tag: string };
type Provided = Layer.Success<ReturnType<typeof hostServices>> | Engine | Store | Ui;

interface Declared<A, S> {
    readonly layer: Layer.Layer<A, Failure, Provided>;
    readonly toolkit?: Toolkit.Any &
        Effect.Effect<{ handle(name: string, params: Schema.Json, toolCallId?: string): Effect.Effect<Stream.Stream<Omit<Tool.HandlerResult<Tool.Any>, 'result'>, Failure | string, NoInfer<A> | Provided | CurrentToolCall>, Failure | string, NoInfer<A> | Provided | CurrentToolCall> }, never, NoInfer<A> | Provided>;
    readonly agents?: Record.ReadonlyRecord<string, Omit<Parameters<EngineInterface['agent']['register']>[0], 'name'> & { readonly isOffered?: boolean }>;
    readonly commands?: Record.ReadonlyRecord<string, Omit<CommandSpec, 'name'>>;
    readonly render?: Render<S, NoInfer<A> | Provided>;
}

class Mod<A, S = never> {
    readonly declared: Declared<A, S>;
    readonly options = MutableRef.make<PluginOptions>({});
    readonly runtime = MutableRef.make(Option.none<ManagedRuntime.ManagedRuntime<A | Dispatch | Provided, Failure>>());
    readonly theme = MutableRef.make<{ readonly over: Option.Option<{ readonly plugin: string; readonly attributes: Frozen<ThemeSetArgs> }>; readonly previews: readonly { readonly plugin: string; readonly attributes: Frozen<ThemeSetArgs> }[] }>({ over: Option.none(), previews: [] });

    constructor(declared: Declared<A, S>) {
        this.declared = declared;
    }

    readonly dispose = Effect.suspend(() => Option.match(MutableRef.getAndSet(this.runtime, Option.none()), { onNone: () => Effect.void, onSome: ({ disposeEffect }) => disposeEffect }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Failure, Mod, type Provided };
