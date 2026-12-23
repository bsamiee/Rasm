import { mount } from '@rasm/claude-harness/mount';
import type { Element } from '@rasm/claude-harness/session/element';
import { Ledger } from '@rasm/claude-harness/session/ledger';
import { Ui } from '@rasm/claude-harness/session/ui';
import type { On } from 'claude-code';
import { Array, DateTime, Effect, HashMap, Layer, Option, Order, Stream, SubscriptionRef } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PANE = 'running';
const BAND = 3;

// --- [OPERATIONS] ----------------------------------------------------------------------

const openPane = (to?: { readonly key: string }) => Ui.use(({ panes }) => panes.open({ id: PANE }, to === undefined ? undefined : { to }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.effect(Ledger, Ledger.make);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

function register(on: On) {
    mount(on, {
        layer,
        hooks: {
            'tool.call': (e, next) => Ledger.use((ledger) => ledger.track(e, next(e))),
            'prompt.submit': (e, next) =>
                Effect.andThen(
                    Ledger.use((ledger) => ledger.settle(e)),
                    next(e),
                ),
        },
        render: {
            state: Stream.unwrap(Ledger.useSync(({ uses }) => SubscriptionRef.changes(uses))).pipe(
                Stream.map((uses) =>
                    uses.pipe(
                        HashMap.toValues,
                        Array.filter((use) => Option.isNone(use.end)),
                        Array.sort(Order.Struct({ start: DateTime.Order, call: Order.String })),
                    ),
                ),
            ),
            AbovePrompt: (e, running, next) =>
                e.props.hasSurvey || !Array.isReadonlyArrayNonEmpty(running)
                    ? next()
                    : Effect.succeed({
                          _tag: 'Box',
                          flexDirection: 'row',
                          gap: 1,
                          children: [
                              { _tag: 'Text', dimColor: true, children: PANE },
                              ...running.slice(0, BAND).map((use): Element<Ui> => ({ _tag: 'Button', key: use.call, onPress: () => openPane({ key: use.call }), children: { _tag: 'Text', wrap: 'truncate-end', children: use.tool } })),
                              ...(running.length > BAND ? [{ _tag: 'Button', key: PANE, label: `+${running.length - BAND}`, onPress: () => openPane() } as const] : []),
                          ],
                      }),
            PromptHint: (_e, running, next) => (Array.isReadonlyArrayNonEmpty(running) ? next({ tail: 'ctrl+x tab reaches the running calls' }) : next()),
            Pane: {
                [PANE]: {
                    title: 'Running',
                    rows: 8,
                    closeOnEscape: true,
                    draw: (_e, running) =>
                        Effect.succeed({
                            _tag: 'Box',
                            flexDirection: 'column',
                            children: Array.match(running, {
                                onEmpty: () => [{ _tag: 'Text', dimColor: true, children: 'no call runs now' }],
                                onNonEmpty: (held) =>
                                    held.map((use): Element => ({
                                        _tag: 'Box',
                                        key: use.call,
                                        flexDirection: 'row',
                                        gap: 2,
                                        children: [
                                            { _tag: 'Text', children: use.tool },
                                            { _tag: 'Text', dimColor: true, children: Option.getOrElse(use.agent, () => 'main') },
                                        ],
                                    })),
                            }),
                        }),
                },
            },
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
