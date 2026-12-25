import { runHook } from '@rasm/claude-mods/hooks/run';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { ModElement } from '@rasm/claude-mods/session/element';
import { Engine } from '@rasm/claude-mods/session/engine';
import { Ui } from '@rasm/claude-mods/session/ui';
import type { On, PluginOptions, RenderElement } from 'claude-code';
import { Array, Context, Effect, Layer, Option, Record, Stream, SubscriptionRef } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const NONE = { calls: 0, refused: 0 };

// --- [TYPES] ---------------------------------------------------------------------------

class CallCounts extends Context.Service<CallCounts>()('@rasm/sazandeh/skills/mod-ui/templates/transcript/CallCounts', { make: SubscriptionRef.make({ tools: Record.empty<string, number>(), turn: NONE, turns: Record.empty<string, typeof NONE>() }) }) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const appendLine = (line: string) => (row: RenderElement) => ModElement.Box({ flexDirection: 'column', children: [row, ModElement.Text({ dimColor: true, children: `  ${line}` })] });
const describeTurn = ({ calls, refused }: typeof NONE) => `calls ${calls} · refused ${refused}`;

const placeTotal = Effect.fnUntraced(function* (turnId: string) {
    const [engine, ui, counts] = yield* Effect.all([Engine, Ui, CallCounts]);
    const { turn } = yield* SubscriptionRef.updateAndGet(counts, (state) => ({ ...state, turns: Record.set(state.turns, turnId, state.turn) }));
    const isDrawnElsewhere = (yield* engine.session.surfaces).some((surface) => surface !== 'terminal');
    yield* isDrawnElsewhere && turn.calls > 0 ? ui.placed.place(turnId) : Effect.void;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const mod = new Mod({
    layer: CallCounts.layer,
    render: {
        state: Stream.unwrap(CallCounts.useSync(SubscriptionRef.changes)),
        ToolUse: (e, { tools }, next) => (e.props.isExpanded === true ? next() : Effect.map(next(), appendLine(`⎿ ${e.props.tool} calls in this session: ${tools[e.props.tool] ?? 0}`))),
        TurnDuration: (_e, { turn }, next) => (turn.calls === 0 ? next() : Effect.map(next(), appendLine(describeTurn(turn)))),
        Placed: (e, { turns }, next) => Option.match(e.surface === 'terminal' ? Option.none() : Record.get(turns, e.props.id), { onNone: () => next(), onSome: (turn) => Effect.succeed(ModElement.Text({ dimColor: true, children: describeTurn(turn) })) }),
        CodeBlock: (e, _counts, next) =>
            e.props.language === 'report' && e.props.isClosed
                ? Effect.sync(() => {
                      const rows = Array.fromIterable(e.props.source.matchAll(/^(?<label>.*?): (?<value>.*)$/gmv)).map(([, label = '', value = '']) => ({ label, value }));
                      const width = rows.reduce((widest, { label }) => Math.max(widest, label.length), 0) + 2;
                      return ModElement.Box({ flexDirection: 'column', children: rows.map(({ label, value }) => ModElement.Text({ children: [ModElement.Text({ dimColor: true, children: label.padEnd(width) }), value] })) });
                  })
                : next(),
    },
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

function register(on: On, options: PluginOptions) {
    registerMod(on, options, mod);
    on('turn.start', ($, e, next) => (e.agentId === undefined ? runHook($, mod, next, (proceed) => Effect.andThen(CallCounts.use(SubscriptionRef.update((state) => ({ ...state, turn: NONE }))), proceed(e))) : next(e)));
    on('turn.complete', ($, e, next) => (e.agentId === undefined ? runHook($, mod, next, (proceed) => Effect.tap(proceed(e), placeTotal(e.turnId))) : next(e)));
    on('tool.call', ($, e, next) =>
        runHook($, mod, next, (proceed) => Effect.tap(proceed(e), ({ deny }) => CallCounts.use(SubscriptionRef.update((state) => ({ ...state, tools: Record.set(state.tools, e.tool, (state.tools[e.tool] ?? 0) + 1), turn: { calls: state.turn.calls + 1, refused: state.turn.refused + (deny === undefined ? 0 : 1) } }))))),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
