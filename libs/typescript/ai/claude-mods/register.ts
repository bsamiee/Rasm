import type { EventResult, On, PluginOptions } from 'claude-code';
import { Effect, MutableRef, Option, Record, Struct } from 'effect';
import type { ModError } from '#/errors';
import { runHook } from '#/hooks/run';
import { Dispatch } from '#/host/dispatch';
import type { Mod } from '#/mod';

// --- [OPERATIONS] ----------------------------------------------------------------------

const named = (prefix: string, names: readonly string[]) => new RegExp(`^${prefix}(?:${names.map(RegExp.escape).join('|')})$`, 'u');

// --- [COMPOSITION] ---------------------------------------------------------------------

function registerMod<A, S>(on: On, options: PluginOptions, mod: Mod<A, S>): void {
    MutableRef.set(mod.options, options);
    const { agents = {}, render, toolkit } = mod.declared;
    on('session.start', {}, ($, e, next) => runHook($, mod, next, (proceed) => proceed(e)));
    on('session.end', { reason: /^(?!(?:clear|resume)$)/v }, (_, e, next) =>
        Effect.runPromise(
            Effect.ensuring(
                Effect.promise(() => next(e)),
                mod.dispose,
            ),
        ),
    );
    on('session.compact', { messages: {} }, ($, e, next) => runHook($, mod, next, (proceed) => Effect.tap(proceed(e), ({ skip }) => (skip === undefined && e.trigger !== 'precompute' && e.agentId === undefined ? Dispatch.use(({ compacted }) => compacted) : Effect.void))));
    on('session.end', { reason: ['clear', 'resume'] }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.andThen(
                Dispatch.use(({ cleared }) => cleared),
                proceed(e),
            ),
        ),
    );
    on('turn.start', {}, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.andThen(
                Dispatch.use(({ started }) => started(e)),
                proceed(e),
            ),
        ),
    );
    on('turn.complete', {}, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.andThen(
                Dispatch.use(({ ended }) => ended(e)),
                proceed(e),
            ),
        ),
    );
    on('tool.run', { tool: named(String.raw`mcp__(?:[A-Za-z0-9\-]|_(?!_))+__`, Record.keys(toolkit?.tools ?? {})) }, ($, e, next) => runHook($, mod, next, (proceed) => Dispatch.use(({ runTool }) => runTool(e, proceed)))).catch((_, e, proceed) =>
        proceed.called ? proceed(e) : { deny: `${e.tool}: ${proceed.error.message ?? proceed.error.kind}` },
    );
    on('agent.offer', { agent: named(String.raw`[A-Za-z0-9_\-]+:`, Record.keys(agents)) }, ($, e, next) => runHook($, mod, next, (proceed) => Dispatch.use(({ isPrivateAgent }) => (isPrivateAgent(e.agent) && next.origin.plugin !== $.plugin.name ? Effect.succeed({ isOffered: false }) : proceed(e))))).catch(() => ({
        isOffered: false,
    }));
    on('ui.render', { component: [...(render === undefined ? [] : Struct.keys(Struct.omit(render, ['state']))), 'AbovePrompt'] }, ($, e, next) => runHook($, mod, next, (proceed) => Dispatch.use(({ draw }) => draw(e, proceed))));
    on('ui.pointer', { scene: Record.keys(render?.Backdrop ?? {}) }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.andThen(
                Dispatch.use(({ pointer }) => pointer(e)),
                proceed(e),
            ),
        ),
    );
    on('ui.close', { id: Record.keys(Record.filter(render?.Pane ?? {}, ({ closes }) => closes !== undefined)) }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.flatMap(
                Dispatch.use(({ closes }) => closes(e)),
                (allowed): Effect.Effect<EventResult<'ui.close'>, ModError> => (allowed ? proceed(e) : Effect.succeed({ value: undefined })),
            ),
        ),
    );
    on('theme.*', {}, ($, e, next) => {
        const { plugin } = next.origin;
        return plugin === $.plugin.name
            ? next(e)
            : next(e).then((answer) => {
                  MutableRef.update(mod.theme, (held) => (answer.deny === undefined ? { over: next.is('theme.set', e) ? Option.some({ plugin, attributes: e }) : Option.none(), previews: [] } : held));
                  return answer;
              });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { registerMod };
