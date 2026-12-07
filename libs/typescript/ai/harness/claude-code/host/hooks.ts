import type { Args, Chunk, EngineInterface, EventName, EventResult, Frozen, Next, StreamingEventName, StreamNext, TurnStepResult } from 'claude-code';
import { type Cause, type Channel, type Effect, Formatter, type Layer, PlatformError, type Record, type Schema } from 'effect';
import type { Engine } from '#/engine';
import type { makePlatform } from '#/host/platform';
import type { Mod } from '#/mod';
import type { Ledger } from '#/session/ledger';
import type { Ui } from '#/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Provided = Layer.Success<ReturnType<typeof makePlatform>> | Engine | Ui | Ledger;
type Failure = Error | { readonly _tag: string };
type Meta = 'budget' | 'signal' | 'origin';
type NonStreamingEvent = Exclude<EventName, StreamingEventName>;
type HookEventName =
    | 'session.start'
    | 'session.end'
    | 'session.compact'
    | 'session.receive'
    | 'session.stop'
    | 'session.attach'
    | 'session.detach'
    | 'session.state'
    | 'plugin.register'
    | 'turn.start'
    | 'turn.complete'
    | 'agent.register'
    | 'agent.offer'
    | 'agent.spawn'
    | 'agent.report'
    | 'tool.describe'
    | 'tool.offer'
    | 'tool.check'
    | 'tool.judge'
    | 'tool.call'
    | 'prompt.submit'
    | 'prompt.section'
    | 'prompt.context'
    | 'prompt.attachment'
    | 'prompt.edit'
    | 'prompt.change'
    | 'prompt.compose'
    | 'prompt.fill'
    | 'prompt.paint'
    | 'prompt.suggest'
    | 'skill.prompt'
    | 'ui.press'
    | 'ui.input'
    | 'ui.select'
    | 'ui.focus'
    | 'ui.scroll'
    | 'ui.tip'
    | 'ui.offer'
    | 'ui.message'
    | 'ui.fault'
    | 'classic.Stop'
    | 'classic.SubagentStop'
    | 'classic.Notification'
    | 'classic.StopFailure'
    | 'classic.PostCompact';
type Proceed<N extends NonStreamingEvent> = ((input: Frozen<Args<N>>) => Effect.Effect<EventResult<N>, PlatformError.PlatformError>) & Pick<Next<N>, Meta>;
type Hook<N extends NonStreamingEvent, R> = (e: Frozen<Args<N>>, next: Proceed<N>) => Effect.Effect<EventResult<N>, Failure, R>;
type TurnStepNext = ((input: Frozen<Args<'turn.step'>>) => Channel.Channel<Chunk<'turn.step'>, Cause.UnknownError, EventResult<'turn.step'>>) &
    Pick<StreamNext<'turn.step'>, Meta> & {
        readonly reply: (result: Pick<TurnStepResult, 'answer' | 'toolUses'>) => Channel.Channel<Chunk<'turn.step'>, never, TurnStepResult>;
    };
type TurnStepHook<R> = (e: Frozen<Args<'turn.step'>>, next: TurnStepNext) => Channel.Channel<Chunk<'turn.step'>, Failure, EventResult<'turn.step'>, unknown, unknown, unknown, R>;
type HookTable<R> = { readonly [N in NonStreamingEvent]?: Hook<N, R> | undefined };
type ModHookTable<R> = { readonly [N in HookEventName]?: Hook<N, R> | undefined } & { readonly 'turn.step'?: TurnStepHook<R> | undefined };
interface AgentDefinition extends Omit<Parameters<EngineInterface['agent']['register']>[0], 'name'> {
    readonly isOffered: boolean;
}
type ToolsFor<A> = Record.ReadonlyRecord<string, Schema.Decoder<unknown, NoInfer<A> | Provided>>;
type FirstMod<A, Extra, S, T extends ToolsFor<A | Extra>> = Omit<Mod<NoInfer<A> | NoInfer<Extra>, S, T>, 'layer'> & {
    readonly layer?: Layer.Layer<A, Failure, Provided>;
};
type ExtraMod<R, B = never, T extends ToolsFor<R | B> = ToolsFor<R | B>> = Omit<Mod<NoInfer<R> | NoInfer<B>, never, T>, 'band' | 'render' | 'layer'> & {
    readonly layer?: Layer.Layer<B, Failure, Provided>;
};
type LayerInput = Layer.Layer<never, Failure, Provided>;

interface Hooks<N extends NonStreamingEvent = NonStreamingEvent, R = never, Extra = never, S = never, T extends ToolsFor<R | Extra> = ToolsFor<R | Extra>> {
    readonly Provided: Provided;
    readonly Failure: Failure;
    readonly Meta: Meta;
    readonly NonStreamingEvent: NonStreamingEvent;
    readonly HookEventName: HookEventName;
    readonly LayerInput: LayerInput;
    readonly Proceed: Proceed<N>;
    readonly Hook: Hook<N, R>;
    readonly HookTable: HookTable<R>;
    readonly ModHookTable: ModHookTable<R>;
    readonly TurnStepNext: TurnStepNext;
    readonly TurnStepHook: TurnStepHook<R>;
    readonly AgentDefinition: AgentDefinition;
    readonly ToolsFor: ToolsFor<R>;
    readonly FirstMod: FirstMod<R, Extra, S, T>;
    readonly ExtraMod: ExtraMod<R, Extra, T>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const attachNextMeta = <F extends object>(fn: F, next: Pick<Next, Meta>) => Object.defineProperty(Object.assign(fn, { budget: next.budget, signal: next.signal, origin: next.origin }), 'budget', { get: () => next.budget });
const toPlatformError = (method: NonStreamingEvent) => (failure: Failure) => (PlatformError.isPlatformError(failure) ? failure : PlatformError.systemError({ _tag: 'Unknown', module: 'hook', method, description: Formatter.format(failure), cause: failure }));

const Hooks = { attachNextMeta, toPlatformError } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hooks };
