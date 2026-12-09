import { mount } from '@rasm/claude-harness/mount';
import type { On, PluginOptions } from 'claude-code';
import { Effect, Layer, Option, Stream, Struct } from 'effect';
import { dreamPass } from '#/hooks/dream/pass';
import { indexGuard } from '#/hooks/index-guard';
import { memoryFork } from '#/hooks/memory-fork';
import { promptRecall } from '#/hooks/prompt-recall';
import { Activity } from '#/hooks/state/activity';
import { Memories } from '#/hooks/state/memories';
import { RecallIndex } from '#/hooks/state/recall-index';
import { Settings } from '#/hooks/state/settings';

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Memories.layer.pipe(Layer.provideMerge(Activity.layer), Layer.provideMerge(Settings.layer), Layer.merge(RecallIndex.layer));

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
                    run: (e, next) =>
                        Effect.tap(next(e), (answer) =>
                            Effect.when(
                                Settings.use((settings) => settings.apply(e.key, answer.value)),
                                Effect.succeed(answer.deny === undefined),
                            ),
                        ),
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
                    const mainAnswer = e.agentId === undefined && e.reason === 'answer';
                    const mainEnded = e.agentId === undefined && e.reason !== 'answer';
                    yield* Effect.when(
                        Effect.gen(function* () {
                            const memories = yield* Memories;
                            const ownerPrompted = yield* memories.consumeOwnerPrompted;
                            yield* indexGuard.syncDirty;
                            const folder = yield* memories.resolveRoot;
                            yield* Option.map(folder, (dir) =>
                                Effect.gen(function* () {
                                    yield* dreamPass.recordSession(dir);
                                    const autoDream = yield* dreamPass.shouldAutoDream(dir);
                                    yield* autoDream ? dreamPass.runAutoDream(dir) : memoryFork.maybeRun(dir, ownerPrompted);
                                }),
                            ).pipe(Effect.transposeOption);
                        }),
                        Effect.succeed(mainAnswer),
                    );
                    yield* Effect.when(
                        Memories.use((memories) => memories.consumeOwnerPrompted),
                        Effect.succeed(mainEnded),
                    );
                    return answer;
                }),
            },
        },
        promptRecall,
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
