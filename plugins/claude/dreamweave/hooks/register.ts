import { mount } from '@rasm/claude-harness/mount';
import type { On, PluginOptions } from 'claude-code';
import { Effect, Layer, Option, Stream, Struct } from 'effect';
import { dreamPass } from '#/hooks/dream/pass';
import { indexGuard } from '#/hooks/index-guard';
import { memoryFork } from '#/hooks/memory-fork';
import { promptRecall } from '#/hooks/prompt-recall';
import { Activity, activityLayer } from '#/hooks/state/activity';
import { Memories, memoriesLayer } from '#/hooks/state/memories';
import { recallIndexLayer } from '#/hooks/state/recall-index';
import { Settings, settingsLayer } from '#/hooks/state/settings';

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = memoriesLayer.pipe(Layer.provideMerge(activityLayer), Layer.provideMerge(settingsLayer), Layer.merge(recallIndexLayer));

function register(on: On, options?: PluginOptions) {
    mount(
        on,
        {
            options,
            layer,
            tools: indexGuard.tools,
            commands: dreamPass.commands,
            render: {
                state: Activity.pipe(Effect.map(Struct.get('stream')), Stream.unwrap),
                SessionMode: (e, active, next) => next({ modes: [...e.props.modes, ...active] }),
            },
            hooks: {
                ...indexGuard.hooks,
                ...dreamPass.hooks,
                'config.set': {
                    match: { key: /^dreamweave\./u },
                    run: (e, next) => Effect.tap(next(e), (answer) => (answer.deny === undefined ? Settings.use((settings) => settings.apply(e.key, answer.value)) : Effect.void)),
                },
                'agent.offer': {
                    match: { agent: /^dreamweave:(?:capture|dream)$/u },
                    run: () => Effect.succeed({ isOffered: false }),
                },
                'agent.spawn': {
                    match: { subagentType: /^dreamweave:(?:capture|dream)$/u },
                    run: (e, next) =>
                        Effect.tap(next(e), (result) =>
                            Option.fromUndefinedOr(result.agentId).pipe(
                                Option.map((agentId) => Memories.use((memories) => memories.registerAgent(agentId, e.subagentType.endsWith(':dream') ? 'dream' : 'fork'))),
                                Effect.transposeOption,
                            ),
                        ),
                },
                'agent.report': {
                    match: { subagentType: /^dreamweave:(?:capture|dream)$/u },
                    run: (e) => Memories.use((memories) => memories.unregisterAgent(e.agentId)).pipe(Effect.as({ consumed: 'dreamweave' })),
                },
                'turn.complete': Effect.fnUntraced(function* (e, next) {
                    const answer = yield* next(e);
                    const answered = Effect.gen(function* () {
                        const memories = yield* Memories;
                        const ownerPrompted = yield* memories.consumeOwnerPrompted;
                        yield* indexGuard.syncDirty;
                        yield* Option.map(
                            yield* memories.resolveRoot,
                            Effect.fnUntraced(function* (folder) {
                                yield* dreamPass.recordSession(folder);
                                yield* (yield* dreamPass.shouldAutoDream(folder)) ? dreamPass.runAutoDream(folder) : memoryFork.maybeRun(folder, ownerPrompted);
                            }),
                        ).pipe(Effect.transposeOption);
                    });
                    const ended = e.reason === 'answer' ? answered : Memories.use((memories) => memories.consumeOwnerPrompted);
                    yield* e.agentId === undefined ? ended : Effect.void;
                    return answer;
                }),
            },
        },
        promptRecall,
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
