import { mount } from '@rasm/claude-harness/mount';
import type { Element } from '@rasm/claude-harness/session/element';
import { Engine } from '@rasm/claude-harness/session/engine';
import type { AgentReportInput, On } from 'claude-code';
import { Context, Effect, Layer, Option, Record, Schema, Stream, Struct, SubscriptionRef } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAMES = { tool: 'survey', agent: 'surveyor' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Dispatch = Schema.Struct({ subagent_type: Schema.String });
const Launched = Schema.Struct({ result: Schema.Struct({ agentId: Schema.String }) });
const Survey = Schema.Struct({ question: Schema.String });
const decodeDispatch = Schema.decodeUnknownOption(Dispatch);
const decodeLaunched = Schema.decodeUnknownOption(Launched);

// --- [SERVICES] ------------------------------------------------------------------------

class Runs extends Context.Service<Runs>()('@rasm/sazandeh/skills/mod-ui/templates/runner-tool/Runs', {
    make: SubscriptionRef.make<Record.ReadonlyRecord<string, { readonly agent: string; readonly status: 'running' | AgentReportInput['status'] }>>({}),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.effect(Runs, Runs.make);

function register(on: On) {
    mount(on, {
        layer,
        hooks: {
            'tool.check': (e, next) =>
                Engine.use(({ plugin: { tools, agents } }) =>
                    Option.contains(Record.get(tools, NAMES.tool), e.tool) || (e.tool === 'Agent' && Option.exists(decodeDispatch(e.input), ({ subagent_type }) => Option.contains(Record.get(agents, NAMES.agent), subagent_type))) ? Effect.succeed({ decision: 'allow' as const }) : next(e),
                ),
            'agent.report': (e, next) => Effect.andThen(Runs.use(SubscriptionRef.update(Record.map((run) => (run.agent === e.agentId ? { ...run, status: e.status } : run)))), next(e)),
        },
        tools: {
            [NAMES.tool]: {
                input: Survey,
                description: 'Starts a read-only agent that answers a question from files of the working directory, returns its agent id at once, and reports to this loop when it ends',
                isDeferred: false,
                run: Effect.fnUntraced(
                    function* ({ question }, e) {
                        const [engine, held] = yield* Effect.all([Engine, Runs]);
                        const agent = yield* Effect.fromOption(Record.get(engine.plugin.agents, NAMES.agent));
                        const called = yield* engine.callTool({ tool: 'Agent', input: { subagent_type: agent, description: question.slice(0, 40), prompt: question }, ...Struct.pick(e, ['agentId']) });
                        return yield* Option.match(decodeLaunched(called), {
                            onNone: () => Effect.succeed({ deny: `${NAMES.tool}: refused, ${called.deny ?? called.text ?? 'Agent tool started no agent'}` }),
                            onSome: ({ result: { agentId } }) => held.pipe(SubscriptionRef.update(Record.set(e.tool_use_id, { agent: agentId, status: 'running' as const })), Effect.as({ result: `started ${NAMES.agent}\n  agent: ${agentId}` })),
                        });
                    },
                    Effect.catchNoSuchElement,
                    Effect.map(Option.getOrElse(() => ({ deny: `${NAMES.tool}: refused, agent type ${NAMES.agent} is not registered` }))),
                ),
            },
        },
        agents: {
            [NAMES.agent]: {
                description: 'Answers one question about the working directory from its files',
                prompt: 'Answer the question from the files of the working directory. Read, never write. Reply in report lines: subject line, then lowercase label: value facts.',
                tools: ['Read', 'Grep', 'Glob'],
                isOffered: false,
            },
        },
        render: {
            state: Stream.unwrap(Runs.useSync(SubscriptionRef.changes)),
            ToolUse: (e, runs, next) =>
                e.props.isExpanded === true
                    ? next()
                    : Option.match(Record.get(runs, e.props.tool_use_id), {
                          onNone: next,
                          onSome: ({ agent, status }) => Effect.map(next(), (row): Element => ({ _tag: 'Box', flexDirection: 'column', children: [row, { _tag: 'Text', dimColor: true, children: `  ⎿ ${NAMES.agent} ${agent} ${status}` }] })),
                      }),
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
