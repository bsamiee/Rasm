import { recordToolCalls } from '@rasm/claude-mods/hooks/record-tool-calls';
import { runHook } from '@rasm/claude-mods/hooks/run';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { ModElement } from '@rasm/claude-mods/session/element';
import { Engine } from '@rasm/claude-mods/session/engine';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import { Ui } from '@rasm/claude-mods/session/ui';
import type { On, PluginOptions, RenderElement } from 'claude-code';
import { Array, Context, DateTime, Effect, HashMap, Layer, Option, Record, Stream, Struct, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Total = { readonly calls: number; readonly refused: number };

class Turns extends Context.Service<Turns>()('@rasm/sazandeh/skills/mod-ui/templates/transcript/Turns', { make: Effect.flatMap(DateTime.now, (start) => SubscriptionRef.make({ start, totals: Record.empty<string, Total>() })) }) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const appendLine = (line: string) => (row: RenderElement) => ModElement.Box({ flexDirection: 'column', children: [row, ModElement.Text({ dimColor: true, children: `  ${line}` })] });
const describeTotal = ({ calls, refused }: Total) => `calls ${calls} · refused ${refused}`;

const totalSince = (records: readonly InstanceType<typeof ToolCalls.Record>[], turn: DateTime.Utc): Total => {
    const calls = records.filter(({ start }) => DateTime.isGreaterThanOrEqualTo(start, turn));
    return { calls: calls.length, refused: calls.filter(({ outcome }) => outcome === 'refused').length };
};

const counts = Effect.all([ToolCalls, Turns]).pipe(
    Effect.map(([{ records }, turns]) =>
        Stream.zipLatestWith(SubscriptionRef.changes(records), SubscriptionRef.changes(turns), (recorded, { start, totals }) => {
            const calls = Array.fromIterable(HashMap.values(recorded));
            return { totals, turn: totalSince(calls, start), tools: Record.map(Array.groupBy(calls, Struct.get('tool')), Array.length) };
        }),
    ),
    Stream.unwrap,
);

const startTurn = Effect.flatMap(DateTime.now, (start) => Turns.use(SubscriptionRef.update((turns) => ({ ...turns, start }))));

const placeTotal = Effect.fnUntraced(function* (turnId: string) {
    const [engine, ui, turns, { records }] = yield* Effect.all([Engine, Ui, Turns, ToolCalls]);
    const recorded = yield* SubscriptionRef.get(records);
    const { totals } = yield* SubscriptionRef.updateAndGet(turns, (held) => ({ ...held, totals: Record.set(held.totals, turnId, totalSince(Array.fromIterable(HashMap.values(recorded)), held.start)) }));
    const surfaces = yield* engine.session.surfaces();
    const isPlaced = surfaces.some((surface) => surface !== 'terminal') && (totals[turnId]?.calls ?? 0) > 0;
    yield* isPlaced ? ui.place(turnId) : Effect.void;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const mod = new Mod({
    layer: Layer.merge(ToolCalls.layer, Turns.layer),
    render: {
        state: counts,
        ToolUse: (e, { tools }, next) => (e.props.isExpanded === true ? next() : Effect.map(next(), appendLine(`⎿ ${e.props.tool} calls in this session: ${tools[e.props.tool] ?? 0}`))),
        TurnDuration: (_e, { turn }, next) => (turn.calls === 0 ? next() : Effect.map(next(), appendLine(describeTotal(turn)))),
        Placed: (e, { totals }, next) => Option.match(e.surface === 'terminal' ? Option.none() : Record.get(totals, e.props.id), { onNone: () => next(), onSome: (total) => Effect.succeed(ModElement.Text({ dimColor: true, children: describeTotal(total) })) }),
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

const register = (on: On, options: PluginOptions) => {
    registerMod(on, options, mod);
    recordToolCalls(on, mod);
    on('turn.start', ($, e, next) => (e.agentId === undefined ? runHook($, mod, next, (proceed) => Effect.andThen(startTurn, proceed(e))) : next(e)));
    on('turn.complete', ($, e, next) => (e.agentId === undefined ? runHook($, mod, next, (proceed) => Effect.tap(proceed(e), placeTotal(e.turnId))) : next(e)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
