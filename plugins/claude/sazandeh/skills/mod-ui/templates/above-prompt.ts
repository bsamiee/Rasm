import { recordToolCalls } from '@rasm/claude-mods/hooks/record-tool-calls';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { ModElement } from '@rasm/claude-mods/session/element';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import { Ui } from '@rasm/claude-mods/session/ui';
import type { On, PluginOptions } from 'claude-code';
import { Array, DateTime, Effect, HashMap, Option, Order, Stream, SubscriptionRef } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const GAP = 1;
const BUTTON = '[  ]'.length;

// --- [OPERATIONS] ----------------------------------------------------------------------

const openRunning = (reveal?: { readonly to: { readonly key: string } }) => Ui.use(({ openPane }) => openPane({ id: 'running' }, reveal));

const running = Stream.unwrap(ToolCalls.useSync(({ records }) => SubscriptionRef.changes(records))).pipe(
    Stream.map((records) =>
        records.pipe(
            HashMap.values,
            Array.filter(({ end }) => Option.isNone(end)),
            Array.sort(Order.Struct({ start: DateTime.Order, call: Order.String })),
        ),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const mod = new Mod({
    layer: ToolCalls.layer,
    render: {
        state: running,
        AbovePrompt: (e, calls, next) =>
            e.props.hasSurvey || Array.isReadonlyArrayEmpty(calls)
                ? next()
                : Effect.sync(() => {
                      const more = `+${calls.length}`.length + BUTTON;
                      const ends = Array.scan(calls, 0, (used, { tool }) => used + tool.length + BUTTON + GAP).slice(1);
                      const fitting = calls.filter((_, index) => (ends[index] ?? 0) + more <= e.props.bodyColumns);
                      return ModElement.Box({
                          flexDirection: 'row',
                          gap: GAP,
                          children: [
                              ...fitting.map(({ call, tool }) => ModElement.Button({ key: call, label: tool, onPress: () => openRunning({ to: { key: call } }) })),
                              ...(fitting.length === calls.length ? [] : [ModElement.Button({ key: 'more', label: `+${calls.length - fitting.length}`, onPress: () => openRunning() })]),
                          ],
                      });
                  }),
        PromptHint: (_e, calls, next) => (Array.isReadonlyArrayEmpty(calls) ? next() : next({ tail: `ctrl+x tab reaches ${calls.length} running` })),
        Pane: {
            running: {
                title: 'Running',
                rows: 8,
                closeOnEscape: true,
                draw: (_e, calls) =>
                    Effect.succeed(
                        ModElement.Box({
                            flexDirection: 'column',
                            children: Array.match(calls, {
                                onEmpty: () => [ModElement.Text({ dimColor: true, children: 'no call runs now' })],
                                onNonEmpty: (rows) =>
                                    rows.map(({ call, tool, agent, command }) =>
                                        ModElement.Box({ key: call, flexDirection: 'row', gap: 2, children: [ModElement.Text({ children: tool }), ModElement.Text({ dimColor: true, wrap: 'truncate-end', children: [Option.getOrElse(agent, () => 'main'), ...Option.toArray(command)].join(' · ') })] }),
                                    ),
                            }),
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
