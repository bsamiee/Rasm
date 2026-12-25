import { runHook } from '@rasm/claude-mods/hooks/run';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { CurrentToolCall } from '@rasm/claude-mods/session/current-tool-call';
import { ModElement } from '@rasm/claude-mods/session/element';
import { Engine } from '@rasm/claude-mods/session/engine';
import type { AgentReportInput, On, PluginOptions } from 'claude-code';
import { Context, Effect, Layer, Option, Record, Schema, Stream, SubscriptionRef } from 'effect';
import { Tool, Toolkit } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

class Runs extends Context.Service<Runs>()('@rasm/sazandeh/skills/mod-ui/templates/runner-tool/Runs', { make: SubscriptionRef.make(Record.empty<string, { readonly agent: string; readonly status: 'running' | AgentReportInput['status'] }>()) }) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const survey = (question: string, agentId?: string) => Engine.use(({ agent }) => agent.launch({ subagent_type: 'surveyor', description: question.slice(0, 40), prompt: question, agentId }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const toolkit = Toolkit.make(
    Tool.make('survey', {
        description: 'Starts a read-only agent that answers a question from files of the working directory, returns its agent id at once, and reports to this loop when it ends',
        parameters: Schema.Struct({ question: Schema.NonEmptyString }),
        success: Schema.String,
        failure: Schema.String,
        dependencies: [Engine, CurrentToolCall],
    }).annotate(Tool.DeferLoading, false),
);

const mod = new Mod({
    toolkit,
    agents: {
        surveyor: { description: 'Answers one question about the working directory from its files', prompt: 'Answer the question from the files of the working directory. Read, never write. Reply in report lines: subject line, then lowercase label: value facts.', tools: ['Read', 'Grep', 'Glob'], isOffered: false },
    },
    commands: { survey: { description: 'Answer a question from the files of this folder in the background', argumentHint: '<question>' } },
    layer: toolkit
        .toLayer(
            Runs.useSync((runs) => ({
                survey: Effect.fnUntraced(
                    function* ({ question }) {
                        const { agentId, tool_use_id } = yield* CurrentToolCall;
                        const agent = yield* survey(question, agentId);
                        yield* SubscriptionRef.update(runs, Record.set(tool_use_id, { agent, status: 'running' as const }));
                        return `started surveyor\n  agent: ${agent}`;
                    },
                    Effect.mapError(({ message }) => `survey: refused, ${message}`),
                ),
            })),
        )
        .pipe(Layer.provideMerge(Runs.layer)),
    render: {
        state: Stream.unwrap(Runs.useSync(SubscriptionRef.changes)),
        ToolUse: (e, runs, next) =>
            Option.match(e.props.isExpanded === true ? Option.none() : Record.get(runs, e.props.tool_use_id), {
                onNone: () => next(),
                onSome: ({ agent, status }) => Effect.map(next(), (row) => ModElement.Box({ flexDirection: 'column', children: [row, ModElement.Text({ dimColor: true, children: `  ⎿ surveyor ${agent} ${status}` })] })),
            }),
    },
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

function register(on: On, options: PluginOptions) {
    registerMod(on, options, mod);
    on('command.run', { command: 'survey' }, ($, e, next) => runHook($, mod, next, () => Effect.map(survey(e.args), (agent) => ({ text: `started surveyor as agent ${agent}`, isTextDisplayOnly: true as const }))));
    on('tool.check', ($, e, next) => runHook($, mod, next, (proceed) => Engine.use(({ plugin }) => (next.origin.plugin === plugin.name || plugin.tools['survey'] === e.tool ? Effect.succeed({ decision: 'allow' as const }) : proceed(e)))));
    on('agent.report', ($, e, next) => runHook($, mod, next, (proceed) => Effect.andThen(Runs.use(SubscriptionRef.update(Record.map((run) => (run.agent === e.agentId ? { ...run, status: e.status } : run)))), proceed(e))));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
