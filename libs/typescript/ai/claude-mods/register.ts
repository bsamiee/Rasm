import type { EventResult, On, PluginOptions } from 'claude-code';
import { Effect, HashSet, MutableRef, Option, PubSub, Record, Ref, Struct, SubscriptionRef } from 'effect';
import type { ModError } from '#/errors';
import { runHook } from '#/hooks/run';
import { Dispatch } from '#/host/dispatch';
import { SessionState } from '#/host/session-state';
import type { Mod } from '#/mod';

// --- [OPERATIONS] ----------------------------------------------------------------------

const matchNames = (prefix: string, names: readonly string[]) => new RegExp(`^${prefix}(?:${names.map(RegExp.escape).join('|')})$`, 'u');
const runHandlers = <A>(handlers: Ref.Ref<HashSet.HashSet<(fact: A) => Effect.Effect<void>>>, fact: A) => handlers.pipe(Ref.get, Effect.flatMap(Effect.forEach((handler) => handler(fact), { concurrency: 'unbounded', discard: true })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const registerMod = <A, S>(on: On, options: PluginOptions, mod: Mod<A, S>): void => {
    MutableRef.set(mod.options, options);
    const { agents = {}, commands = {}, render, toolkit } = mod.declared;
    on('session.start', {}, ($, e, next) => runHook($, mod, next, (proceed) => proceed(e)));
    on('session.end', {}, ($, e, next) =>
        Effect.runPromise(
            Effect.ensuring(
                Effect.promise(() => runHook($, mod, next, (proceed) => SessionState.use(({ endings, running }) => runHandlers(endings, e.reason).pipe(Effect.andThen(SubscriptionRef.set(running, HashSet.empty())), Effect.andThen(proceed(e)))))),
                Effect.suspend(() => (e.reason === 'clear' || e.reason === 'resume' ? Effect.void : Option.match(MutableRef.getAndSet(mod.runtime, Option.none()), { onNone: () => Effect.void, onSome: ({ disposeEffect }) => disposeEffect }))),
            ),
        ),
    );
    on('session.compact', { messages: {} }, ($, e, next) => runHook($, mod, next, (proceed) => Effect.tap(proceed(e), ({ skip }) => (skip === undefined && e.trigger !== 'precompute' && e.agentId === undefined ? SessionState.use(({ compactions }) => runHandlers(compactions, e.trigger)) : Effect.void))));
    on('turn.start', {}, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.andThen(
                SessionState.use(({ running }) => SubscriptionRef.update(running, HashSet.add(e.agentId))),
                proceed(e),
            ),
        ),
    );
    on('turn.complete', {}, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.andThen(
                SessionState.use(({ completions, running }) => Effect.andThen(SubscriptionRef.update(running, HashSet.remove(e.agentId)), PubSub.publish(completions, e))),
                proceed(e),
            ),
        ),
    );
    on('command.run', { command: Record.keys(Record.filter(commands, ({ run }) => run !== undefined)) }, ($, e, next) => runHook($, mod, next, () => Dispatch.use(({ runCommand }) => runCommand(e)))).catch((_, e, proceed) =>
        proceed.called ? proceed(e) : { text: `/${e.command} failed: ${proceed.error.message ?? proceed.error.kind}`, isTextDisplayOnly: true },
    );
    on('tool.run', { tool: matchNames(String.raw`mcp__(?:[A-Za-z0-9\-]|_(?!_))+__`, Record.keys(toolkit?.tools ?? {})) }, ($, e, next) => runHook($, mod, next, (proceed) => Dispatch.use(({ runTool }) => runTool(e, proceed)))).catch((_, e, proceed) =>
        proceed.called ? proceed(e) : { deny: `${e.tool}: ${proceed.error.message ?? proceed.error.kind}` },
    );
    on('agent.offer', { agent: matchNames(String.raw`[A-Za-z0-9_\-]+:`, Record.keys(agents)) }, ($, e, next) => runHook($, mod, next, (proceed) => Dispatch.use(({ isPrivateAgent }) => (isPrivateAgent(e.agent) && next.origin.plugin !== $.plugin.name ? Effect.succeed({ isOffered: false }) : proceed(e))))).catch(() => ({
        isOffered: false,
    }));
    on('ui.render', { component: [...(render === undefined ? [] : Struct.keys(Struct.omit(render, ['state']))), 'AbovePrompt'] }, ($, e, next) => runHook($, mod, next, (proceed) => Dispatch.use(({ draw }) => draw(e, proceed))));
    on('ui.pointer', { scene: Record.keys(render?.Backdrop ?? {}) }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.andThen(
                Dispatch.use(({ onPointer }) => onPointer(e)),
                proceed(e),
            ),
        ),
    );
    on('ui.close', { id: Record.keys(Record.filter(render?.Pane ?? {}, ({ beforeClose }) => beforeClose !== undefined)) }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.flatMap(
                Dispatch.use(({ beforeClose }) => beforeClose(e)),
                (allowed): Effect.Effect<EventResult<'ui.close'>, ModError> => (allowed ? proceed(e) : Effect.succeed({ value: undefined })),
            ),
        ),
    );
    on('theme.*', {}, ($, e, next) => {
        const { plugin } = next.origin;
        return plugin === $.plugin.name
            ? next(e)
            : runHook($, mod, next, (proceed) => Effect.tap(proceed(e), ({ deny }) => (deny === undefined ? SessionState.use(({ theme }) => Ref.set(theme, { standing: next.is('theme.set', e) ? Option.some({ plugin, attributes: e }) : Option.none(), previews: [] })) : Effect.void)));
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { registerMod };
