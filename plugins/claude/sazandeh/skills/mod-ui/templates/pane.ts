import { mount } from '@rasm/claude-harness/mount';
import type { Element } from '@rasm/claude-harness/session/element';
import { Ui } from '@rasm/claude-harness/session/ui';
import type { On } from 'claude-code';
import { Context, Data, Duration, Effect, Exit, Layer, Option, Predicate, Record, Schema, Stream, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Drawn = Element<Calls | Ui>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PANES = { list: 'calls', form: 'forget' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Status = Schema.Literals(['running', 'refused', 'failed', 'ended']);
const decodeStatus = Schema.decodeUnknownOption(Status);
class Call extends Data.Class<{ readonly key: string; readonly tool: string; readonly agent: Option.Option<string>; readonly status: (typeof Status)['Type']; readonly took: Option.Option<Duration.Duration> }> {}
class Held extends Data.Class<{ readonly calls: readonly Call[]; readonly forgets: (typeof Status)['Type']; readonly tool: Option.Option<string> }> {
    get doomed() {
        return this.calls.filter((call) => call.status === this.forgets && Option.match(this.tool, { onNone: () => true, onSome: (named) => named === call.tool }));
    }
    get counts() {
        return Status.literals.map((status) => [status, this.calls.filter((call) => call.status === status)] as const).filter(([, calls]) => calls.length > 0);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class Calls extends Context.Service<Calls>()('@rasm/sazandeh/skills/mod-ui/templates/pane/Calls', { make: SubscriptionRef.make(new Held({ calls: [], forgets: 'ended', tool: Option.none() })) }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const change = (update: (held: Held) => Held) => Calls.use(SubscriptionRef.update(update));
const close = Ui.use(({ panes }) => panes.close({ id: PANES.form }));
const summary = (held: Held) => held.counts.map(([status, calls]) => `${calls.length} ${status}`).join(' · ');

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.effect(Calls, Calls.make);

function register(on: On) {
    mount(on, {
        layer,
        hooks: {
            'tool.call': (e, next) => {
                const call = new Call({ key: e.tool_use_id, tool: e.tool, agent: Option.fromUndefinedOr(e.agentId), status: 'running', took: Option.none() });
                const settle = (status: Call['status'], took: Option.Option<Duration.Duration>) => change((held) => new Held({ ...held, calls: held.calls.map((kept) => (kept.key === call.key ? new Call({ ...kept, status, took }) : kept)) }));
                return change((held) => new Held({ ...held, calls: [...held.calls, call] })).pipe(
                    Effect.andThen(Effect.timed(next(e))),
                    Effect.onExit((exit) => Exit.match(exit, { onFailure: () => settle('failed', Option.none()), onSuccess: ([took, result]) => settle(result.deny === undefined ? 'ended' : 'refused', Option.some(took)) })),
                    Effect.map(([, result]) => result),
                );
            },
        },
        render: {
            state: Stream.unwrap(Calls.useSync(SubscriptionRef.changes)),
            AbovePrompt: (e, held, next) =>
                e.props.hasSurvey || held.calls.length === 0
                    ? next()
                    : Effect.succeed<Drawn>({ _tag: 'Box', flexDirection: 'row', gap: 1, children: [{ _tag: 'Text', dimColor: true, children: summary(held) }, ...Record.values(PANES).map((id): Drawn => ({ _tag: 'Button', key: id, label: id, onPress: () => Ui.use(({ panes }) => panes.open({ id })) }))] }),
            Pane: {
                [PANES.list]: {
                    title: 'Calls',
                    columns: 48,
                    rows: 12,
                    closeOnEscape: true,
                    draw: (e, held) =>
                        Effect.succeed<Drawn>({
                            _tag: 'Box',
                            flexDirection: 'column',
                            children: [
                                { _tag: 'Text', dimColor: held.calls.length === 0 || e.props.placement !== 'widget', children: held.calls.length === 0 ? 'no tool call ran in this session yet' : summary(held) },
                                ...(e.props.placement === 'widget' ? [] : held.counts).flatMap(([status, calls]): readonly Drawn[] => [
                                    { _tag: 'Text', weight: 'semibold', children: status },
                                    ...calls.map((call): Drawn => ({
                                        _tag: 'Box',
                                        key: call.key,
                                        flexDirection: 'row',
                                        gap: 2,
                                        children: [
                                            { _tag: 'Text', children: call.tool },
                                            { _tag: 'Text', dimColor: true, wrap: 'truncate-end', children: [Option.getOrElse(call.agent, () => 'main'), ...Option.toArray(call.took).map((took) => Duration.format(Duration.millis(Math.round(Duration.toMillis(took)))))].join(' · ') },
                                        ],
                                    })),
                                ]),
                            ],
                        }),
                },
                [PANES.form]: {
                    title: 'Forget',
                    rows: 8,
                    closeOnEscape: true,
                    holdToasts: true,
                    draw: (_e, held) =>
                        Effect.succeed<Drawn>({
                            _tag: 'Box',
                            flexDirection: 'column',
                            children: [
                                { _tag: 'Text', children: `forget ${held.forgets} calls of ${Option.getOrElse(held.tool, () => 'every tool')}` },
                                { _tag: 'Select', key: 'status', label: 'Status', value: held.forgets, options: Status.literals.map((status) => ({ value: status })), onSelect: (value) => change((kept) => new Held({ ...kept, forgets: Option.getOrElse(decodeStatus(value), () => kept.forgets) })) },
                                { _tag: 'Input', key: 'tool', label: 'Tool', placeholder: 'every tool', onSubmit: (value) => change((kept) => new Held({ ...kept, tool: Option.liftPredicate(value.trim(), Predicate.isTruthy) })) },
                                { _tag: 'Progress', label: 'Forgets', value: held.doomed.length, max: Math.max(held.calls.length, 1), valueText: `${held.doomed.length} of ${held.calls.length}` },
                                {
                                    _tag: 'Box',
                                    flexDirection: 'row',
                                    gap: 2,
                                    children: [
                                        { _tag: 'Button', key: 'forget', label: 'Forget', variant: 'primary', onPress: () => change((kept) => new Held({ ...kept, calls: kept.calls.filter((call) => !kept.doomed.includes(call)) })).pipe(Effect.andThen(close)) },
                                        { _tag: 'Button', key: 'cancel', label: 'Cancel', role: 'dismiss', onPress: () => close },
                                    ],
                                },
                            ],
                        }),
                },
            },
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
