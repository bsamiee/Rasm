import { mount } from '@rasm/claude-harness/mount';
import type { Element } from '@rasm/claude-harness/session/element';
import type { AgentReportResult, On, PluginOptions } from 'claude-code';
import { Array, Effect, HashMap, Layer, Option, Predicate, Stream, Struct } from 'effect';
import { dreamPass } from '#/hooks/dream/pass';
import { indexGuard } from '#/hooks/index-guard';
import { memoryFork } from '#/hooks/memory-fork';
import { promptRecall } from '#/hooks/prompt-recall';
import { Activity } from '#/hooks/state/activity';
import { Memories } from '#/hooks/state/memories';
import { RecallIndex } from '#/hooks/state/recall-index';
import { Settings } from '#/hooks/state/settings';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runs = (line: Parameters<typeof Activity.plain>[0], tone: Omit<Extract<Element, { readonly _tag: 'Text' }>, '_tag' | 'children'>): readonly Element[] => line.map((run): Element => (Predicate.isString(run) ? { _tag: 'Text', ...tone, children: run } : { _tag: 'Text', color: run.color, children: run.text }));

// --- [COMPOSITION] ---------------------------------------------------------------------

function register(on: On, options?: PluginOptions) {
    mount(
        on,
        {
            options,
            layer: Layer.mergeAll(Layer.effect(Memories, Memories.make).pipe(Layer.provideMerge(Layer.effect(Activity, Activity.make))), Layer.effect(Settings, Settings.make), Layer.effect(RecallIndex, RecallIndex.make)),
            tools: indexGuard.tools,
            commands: dreamPass.commands,
            render: {
                state: Activity.pipe(Effect.map(Struct.get('stream')), Stream.unwrap),
                SessionMode: (_e, { marks }, next) => Array.match(marks, { onEmpty: () => next(), onNonEmpty: (held) => Effect.map(next(), (modes): Element => ({ _tag: 'Box', gap: 1, children: [modes, ...held.map(({ line, color }): Element => ({ _tag: 'Text', children: runs(line, { color }) }))] })) }),
                Placed: (e, { notices }, next) => notices.pipe(HashMap.get(e.props.id), Option.match({ onNone: () => next(), onSome: (line) => Effect.succeed<Element>({ _tag: 'Text', italic: true, children: runs([`${e.props.plugin}: `, ...line], { dimColor: true }) }) })),
            },
            hooks: {
                ...indexGuard.hooks,
                ...dreamPass.hooks,
                'config.set': (e, next) => Effect.tap(next(e), (answer) => (answer.deny === undefined ? Settings.use((settings) => settings.apply(e.key, answer.value)) : Effect.void)),
                'agent.offer': (e, next) => Effect.flatMap(Memories, (memories) => (Option.isSome(memories.roleOf(e.agent)) ? Effect.succeed({ isOffered: false }) : next(e))),
                'agent.spawn': (e, next) =>
                    Effect.tap(next(e), (result) =>
                        Memories.use((memories) =>
                            Option.all({ agentId: Option.fromUndefinedOr(result.agentId), role: memories.roleOf(e.subagentType) }).pipe(
                                Option.map(({ agentId, role }) => memories.registerAgent(agentId, role)),
                                Effect.transposeOption,
                            ),
                        ),
                    ),
                'agent.report': (e, next) => Memories.use((memories) => Option.match(memories.roleOf(e.subagentType), { onNone: () => next(e), onSome: () => memories.unregisterAgent(e.agentId).pipe(Effect.as<AgentReportResult>({ consumed: e.subagentType })) })),
                'turn.complete': (e, next) =>
                    Effect.tap(
                        next(e),
                        e.agentId === undefined
                            ? Effect.gen(function* () {
                                  const memories = yield* Memories;
                                  const prompt = yield* memories.consumeOwnerPrompt;
                                  const root = yield* e.reason === 'answer' ? indexGuard.syncDirty.pipe(Effect.andThen(memories.resolveRoot)) : Effect.succeedNone;
                                  yield* root.pipe(
                                      Option.map(
                                          Effect.fnUntraced(function* (folder) {
                                              yield* dreamPass.recordSession(folder).pipe(Effect.when(memories.hasChanged));
                                              yield* (yield* dreamPass.shouldAutoDream(folder)) ? dreamPass.runAutoDream(folder) : memoryFork(folder, prompt);
                                          }),
                                      ),
                                      Effect.transposeOption,
                                  );
                              })
                            : Effect.void,
                    ),
            },
        },
        promptRecall,
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
