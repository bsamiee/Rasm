import { recordToolCalls } from '@rasm/claude-mods/hooks/record-tool-calls';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { ModElement } from '@rasm/claude-mods/session/element';
import { Engine } from '@rasm/claude-mods/session/engine';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import { Ui } from '@rasm/claude-mods/session/ui';
import type { On, PluginOptions } from 'claude-code';
import { Array, Context, DateTime, Duration, Effect, HashMap, Layer, Option, Order, Record, Stream, Struct, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class CallFilter extends Context.Service<CallFilter>()('@rasm/sazandeh/skills/mod-ui/templates/pane/CallFilter', { make: SubscriptionRef.make({ tool: '', text: '' }) }) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const setFilter = (change: Partial<{ readonly tool: string; readonly text: string }>) => CallFilter.use(SubscriptionRef.update((filter) => ({ ...filter, ...change })));
const close = Engine.use(({ ui }) => ui.close({ id: 'filter' }));

const callTable = Effect.all([ToolCalls, CallFilter]).pipe(
    Effect.map(([{ records }, filter]) =>
        Stream.zipLatestWith(SubscriptionRef.changes(records), SubscriptionRef.changes(filter), (recorded, { tool, text }) => {
            const calls = Array.sort(HashMap.values(recorded), Order.Struct({ start: DateTime.Order }));
            const matching = calls.filter((call) => call.tool.startsWith(tool) && [call.tool, ...Option.toArray(call.command)].join(' ').includes(text));
            const outcomes = Record.toEntries(Array.groupBy(matching, ({ outcome }): string => outcome)).map(([outcome, group]) => `${group.length} ${outcome}`);
            return { tool, text, matching, tools: Array.dedupe(calls.map(Struct.get('tool'))), summary: [`${matching.length} of ${calls.length} calls`, ...outcomes].join(' · ') };
        }),
    ),
    Stream.unwrap,
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const mod = new Mod({
    layer: Layer.merge(ToolCalls.layer, CallFilter.layer),
    render: {
        state: callTable,
        AbovePrompt: (e, { summary, tools }, next) =>
            e.props.hasSurvey || Array.isReadonlyArrayEmpty(tools)
                ? next()
                : Effect.succeed(ModElement.Box({ flexDirection: 'row', gap: 1, children: Record.toEntries({ calls: summary, filter: 'filter' }).map(([key, label]) => ModElement.Button({ key, label, onPress: () => Ui.use(({ openPane }) => openPane({ id: key })) })) })),
        Pane: {
            calls: {
                title: 'Calls',
                columns: 48,
                rows: 12,
                closeOnEscape: true,
                beforeClose: Effect.as(setFilter({ tool: '', text: '' }), true),
                draw: (e, { matching, summary }) =>
                    Effect.succeed(
                        ModElement.Box({
                            flexDirection: 'column',
                            children: Array.match(matching, {
                                onEmpty: () => [ModElement.Text({ dimColor: true, children: 'no tool call to show' })],
                                onNonEmpty: (calls) => [
                                    ModElement.Text({ dimColor: true, children: summary }),
                                    ...Record.toEntries(e.props.placement === 'widget' ? {} : Array.groupBy(calls, ({ agent }) => Option.getOrElse(agent, () => 'main'))).flatMap(([agent, group]) => [
                                        ModElement.Text({ weight: 'semibold', children: agent }),
                                        ...group.map(({ call, tool, command, outcome, start, end }) =>
                                            ModElement.Box({
                                                key: call,
                                                flexDirection: 'row',
                                                gap: 2,
                                                children: [
                                                    ModElement.Text({ children: tool }),
                                                    ModElement.Text({ dimColor: true, wrap: 'truncate-end', children: [...(outcome === 'ended' ? [] : [outcome]), ...Option.toArray(end).map((at) => start.pipe(DateTime.distance(at), Duration.format)), ...Option.toArray(command)].join(' · ') }),
                                                ],
                                            }),
                                        ),
                                    ]),
                                ],
                            }),
                        }),
                    ),
            },
            filter: {
                title: 'Filter',
                rows: 8,
                closeOnEscape: true,
                holdToasts: true,
                draw: (_e, { tool, text, tools, matching, summary }) =>
                    Effect.succeed(
                        ModElement.Box<CallFilter | Engine>({
                            flexDirection: 'column',
                            children: [
                                ModElement.Select({ key: 'tool', label: 'Tool', value: tool, options: [{ value: '', label: 'every tool' }, ...tools.map((value) => ({ value }))], onSelect: (value) => setFilter({ tool: value }) }),
                                ModElement.Input<CallFilter | Engine>({ key: 'text', label: 'Text', placeholder: 'any text', value: text, onInput: (value) => setFilter({ text: value }), onSubmit: () => close }),
                                ModElement.Text({ dimColor: true, children: `shows ${tool === '' ? 'every tool' : tool} with ${text === '' ? 'any text' : text}` }),
                                ModElement.Progress({ label: 'Matches', value: matching.length, valueText: summary }),
                                ModElement.Box({
                                    flexDirection: 'row',
                                    gap: 2,
                                    children: [ModElement.Button({ key: 'done', label: 'Done', variant: 'primary', onPress: () => close }), ModElement.Button({ key: 'clear', label: 'Clear', role: 'dismiss', onPress: () => Effect.andThen(setFilter({ tool: '', text: '' }), close) })],
                                }),
                            ],
                        }),
                    ),
            },
        },
    },
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const register = (on: On, options: PluginOptions) => {
    registerMod(on, options, mod);
    recordToolCalls(on, mod);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
