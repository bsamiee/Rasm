import { Call, Report, Row } from '@rasm/agent-report';
import { Format } from '@rasm/format';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Element } from '@rasm/macos-automation/element';
import { Event } from '@rasm/macos-automation/event';
import { Handles } from '@rasm/mcp/server';
import { Array, Context, DateTime, Effect, HashMap, HashSet, Layer, Option, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { InterfaceIndex } from '#/interface-index';
import { Outline } from '#/outline';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type TrackedInstances = HashMap.HashMap<
    Instance['instance'],
    {
        readonly name: Option.Option<string>;
        readonly url: Option.Option<URL>;
        readonly unresponsive: Option.Option<(typeof Event.InstanceEvent.Type)['at']>;
        readonly secure: readonly (typeof Event.InstanceEvent.fields.change.cases.prompting.Type)[];
    }
>;
interface NoticeInput {
    readonly instance: Instance['instance'];
    readonly changed: Option.Option<typeof Event.InstanceEvent.Type>;
    readonly before: TrackedInstances;
    readonly after: TrackedInstances;
    readonly targets: readonly Target[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WINDOWED = Schema.is(Element.cases.container.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt']));

// --- [OPERATIONS] ----------------------------------------------------------------------

const notify = (push: boolean, lines: readonly Row[], { key, ...rest }: { readonly key?: string; readonly row?: ReturnType<typeof Handles.RowChange.Shown | typeof Handles.RowChange.Cleared>; readonly state?: Context.Context<never> } = {}) =>
    Option.some({ ...rest, ...(Array.isReadonlyArrayNonEmpty(lines) ? { notice: { text: Report.text(new Report({ rows: lines })), push, ...UndefinedOr.match(key, { onUndefined: () => ({}), onDefined: (held) => ({ key: held }) }) } } : {}) });
const observe = (tracked: TrackedInstances, { changed, targets }: Pick<NoticeInput, 'changed' | 'targets'>): readonly [TrackedInstances, readonly NoticeInput[]] => {
    const write = (held: TrackedInstances, instance: Instance['instance'], change: (each: HashMap.HashMap.Value<TrackedInstances>) => HashMap.HashMap.Value<TrackedInstances>) =>
        HashMap.modifyAt(held, instance, (found) => Option.some(change(Option.getOrElse(found, () => ({ name: Option.none(), url: Option.none(), unresponsive: Option.none(), secure: [] })))));
    return Option.match(changed, {
        onNone: () =>
            [
                tracked,
                Iterator.from(HashMap.keys(HashMap.filter(tracked, ({ secure }) => Array.isReadonlyArrayNonEmpty(secure))))
                    .map((instance) => ({ instance, changed, before: tracked, after: tracked, targets }))
                    .toArray(),
            ] as const,
        onSome: ({ instance, at, change }) => {
            const after = Event.InstanceEvent.fields.change.matchOrElse(
                change,
                {
                    started: ({ name, identifier, url }) => write(tracked, instance, (each) => ({ ...each, name: Option.orElse(Option.fromUndefinedOr(name ?? identifier), () => each.name), url: Option.orElse(Option.fromUndefinedOr(url), () => each.url) })),
                    prompting: (prompted) => (prompted.secure === undefined ? tracked : write(tracked, instance, (each) => ({ ...each, secure: [...each.secure.filter(({ container }) => container !== prompted.container), prompted] }))),
                    closed: ({ container }) => HashMap.modify(tracked, instance, (each) => ({ ...each, secure: each.secure.filter((prompted) => prompted.container !== container) })),
                    status: ({ status }) => write(tracked, instance, (each) => ({ ...each, unresponsive: Instance.State.Status.isAnyOf(['unresponsive'])(status) ? Option.orElse(each.unresponsive, () => Option.some(at)) : Option.none() })),
                    exited: ({ termination }) => (termination.reportPending === true ? HashMap.modify(tracked, instance, (each) => ({ ...each, unresponsive: Option.none(), secure: [] })) : HashMap.remove(tracked, instance)),
                },
                () => tracked,
            );
            return [after, [{ instance, changed, before: tracked, after, targets }]] as const;
        },
    });
};
const route = ({ instance, changed, before, after, targets }: NoticeInput, state: Context.Context<never>) => {
    const target = Context.get(state, Target);
    const known = Option.flatMap(
        Option.orElse(HashMap.get(after, instance), () => HashMap.get(before, instance)),
        Struct.get('url'),
    );
    const attached = target.attaches({ instance, url: Option.getOrUndefined(known) });
    const narrated = HashSet.has(target.holding, instance);
    const named = (each: Instance['instance']) => Option.flatMap(HashMap.get(before, each), Struct.get('name'));
    const application = Option.getOrElse(named(instance), () => instance);
    const stalled = Option.flatMap(HashMap.get(before, instance), Struct.get('unresponsive'));
    const held = Option.filter(Context.get(state, InterfaceIndex.Last), (read) => read.instance === instance);
    const stated = (container: number, sequence: number) => Option.exists(held, ({ snapshots }) => Option.exists(HashMap.get(snapshots, container), (read) => sequence <= read.sequence));
    const head = ({ _tag, kind, container, title }: Extract<(typeof Event.InstanceEvent.Type)['change'], { readonly container: number }>) => [application, _tag, ...Outline.caption(kind, container, title)];
    const ask = (prompted: HashMap.HashMap.Value<TrackedInstances>['secure'][number]) => {
        const roles = Record.fromEntries(Record.collect(Record.getSomes({ default: Option.fromUndefinedOr(prompted.default), cancel: Option.fromUndefinedOr(prompted.cancel) }), (role, ref) => [`${ref}`, role] as const));
        const answers = prompted.answers.map(({ ref, label }) => [...Array.fromNullishOr(label).map(Format.quoted), InterfaceIndex.refer('action', ref), ...Option.toArray(Record.get(roles, `${ref}`)).map((role) => `(${role})`)].join(' '));
        const field = Array.fromNullishOr(prompted.secure).flatMap(({ ref, label }) => [['secure', InterfaceIndex.refer('text', ref), ...Array.fromNullishOr(label).map(Format.quoted)].join(' '), 'person fills field']);
        const answer = Option.map(Option.fromUndefinedOr(prompted.default), (ref) => Call.of(Tools.act, { steps: [{ at: InterfaceIndex.refer('action', ref) }] }));
        const read = Call.of(Tools.inspect, { in: InterfaceIndex.refer(prompted.kind, prompted.container) });
        return new Row({
            head: head(prompted),
            ...Array.match(prompted.text, { onEmpty: () => ({}), onNonEmpty: (lines) => ({ value: Format.quoted(lines.join(' ')) }) }),
            facts: [...answers, ...field, ...Array.fromNullishOr(prompted.activation).flatMap(Instance.ActivationState.matchOrElse({ foreground: ({ _tag }) => [_tag] }, Array.empty<string>))],
            ...(prompted.secure === undefined ? { call: target.targets(instance) ? Option.getOrElse(answer, () => read) : Target.open(application) } : {}),
        });
    };
    const prompt = Option.flatMap(HashMap.get(after, instance), ({ secure }) => Array.last(secure));
    const row = Option.match(attached ? prompt : Option.none(), { onNone: () => ({ row: Handles.RowChange.Cleared({ key: instance }) }), onSome: (prompted) => ({ row: Handles.RowChange.Shown({ row: { key: instance, text: Report.text(new Report({ rows: [ask(prompted)] })) } }) }) });
    const told = Option.filter(changed, () => attached);
    return Option.match(told, {
        onNone: () => (Option.isNone(changed) ? notify(false, [], row) : Option.none()),
        onSome: ({ sequence, at, change }) =>
            Event.InstanceEvent.fields.change.matchOrElse(
                change,
                {
                    opened: (opening) => (narrated && WINDOWED(opening.kind) && !stated(opening.container, sequence) ? notify(false, [new Row({ head: head(opening) })]) : Option.none()),
                    closed: (closing) => {
                        const drives = ({ holds }: Target) => holds.some((hold) => Option.exists(named(hold.instance), (name) => name === closing.front));
                        const fronted = Array.fromNullishOr(closing.front).flatMap((front) => [`front ${Format.quoted(front)}`, ...(Array.countBy(targets, drives) > (drives(target) ? 1 : 0) ? ['front taken by another agent'] : [])]);
                        const left = Option.match(held, { onNone: () => state, onSome: (read) => Context.add(state, InterfaceIndex.Last, Option.some(InterfaceIndex.close(read, sequence, closing.container, [`${closing._tag} ${DateTime.formatIso(at)}`, ...fronted]))) });
                        const shown = narrated && (WINDOWED(closing.kind) || closing.front !== undefined) && !stated(closing.container, sequence);
                        return notify(false, shown ? [new Row({ head: head(closing), facts: fronted })] : [], { ...row, state: left });
                    },
                    prompting: (prompted) => notify(true, [ask(prompted)], row),
                    consenting: ({ _tag, granted }) =>
                        UndefinedOr.match(granted, {
                            onUndefined: () => notify(true, [new Row({ head: [application, _tag], facts: ['awaits person'] })], { row: Handles.RowChange.Shown({ row: { key: instance, text: `${application}: awaiting Automation consent` } }) }),
                            onDefined: (answered) => notify(true, [new Row({ head: [application, _tag], facts: [answered ? 'granted' : 'denied'] })], { row: Handles.RowChange.Cleared({ key: instance }) }),
                        }),
                    hidden: ({ _tag, hidden }) => (!narrated || targets.some(({ holds }) => holds.some((hold) => hold._tag === 'Launching' && hold.instance === instance)) ? Option.none() : notify(false, [new Row({ head: [application, _tag], value: `${hidden}` })])),
                    status: ({ status }) => {
                        const lasted = Option.map(stalled, (began) => `stalled ${Report.format.duration(DateTime.distance(began, at))}`);
                        const facts = [...Instance.State.Status.facts(status), ...Option.toArray(lasted)];
                        return Option.isSome(stalled) === Instance.State.Status.isAnyOf(['unresponsive'])(status) ? Option.none() : notify(true, [new Row({ head: [application, status._tag], facts })], { key: instance });
                    },
                    announced: ({ _tag, text, priority }) => (narrated ? notify(false, [new Row({ head: [application, _tag], value: Format.quoted(text), facts: priority === 'high' ? [`priority ${priority}`] : [] })]) : Option.none()),
                    reported: ({ _tag, report }) => Option.flatMap(stalled, () => notify(true, [new Row({ head: [application, _tag, report.kind], value: Format.path(report.url), facts: Array.fromNullishOr(report.event).map((cause) => `event ${cause}`) })])),
                    sampled: ({ _tag, report }) => Option.flatMap(stalled, () => notify(true, [new Row({ head: [application, _tag], value: Format.path(report) })])),
                    exited: ({ _tag, termination }) => {
                        const ended = Instance.State.Termination.match(termination, { status: ({ status }) => (status === 0 ? [] : [`status ${status}`]), signal: ({ signal }) => [`signal ${signal}`], unread: ({ failure }) => [failure.message] });
                        const pending = termination.reportPending === true;
                        const report = Array.fromNullishOr(termination.report).map((read) => Result.match(read, { onSuccess: ({ kind, url }) => `${kind} report ${Format.path(url)}`, onFailure: ({ message }) => message }));
                        const failed = [...ended, ...(termination.detail ?? []).map(String.noCase()), ...(pending ? ['report pending'] : []), ...report];
                        const facts = [...failed, ...(targets.some((each) => each.quitting(instance)) ? ['quit by another agent'] : [])];
                        const left = { ...row, key: instance, state: pending ? state : Context.add(state, Target, target.without([instance])) };
                        return target.quitting(instance) ? notify(false, [], left) : notify(narrated || Array.isReadonlyArrayNonEmpty(failed), [new Row({ head: [application, _tag], facts })], left);
                    },
                },
                () => Option.none(),
            ),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Notices = {
    layer: Layer.effectDiscard(
        Effect.gen(function* () {
            const [server, served] = yield* Effect.all([AutomationClient, Handles]);
            const stream = Stream.merge(
                Stream.map(server.changes, (changed): { readonly changed: NoticeInput['changed']; readonly targets?: NoticeInput['targets'] } => ({ changed: Option.some(changed) })),
                Stream.map(Stream.changes(served.states(Target)), (targets) => ({ changed: Option.none<typeof Event.InstanceEvent.Type>(), targets })),
            ).pipe(
                Stream.mapAccum(
                    (): { readonly tracked: TrackedInstances; readonly targets: NoticeInput['targets'] } => ({ tracked: HashMap.empty(), targets: [] }),
                    (held, { changed, targets = held.targets }) => {
                        const [tracked, found] = observe(held.tracked, { changed, targets });
                        return [{ tracked, targets }, found] as const;
                    },
                ),
            );
            yield* served.events({ stream, route, press: (key) => Effect.flatMap(Schema.decodeEffect(Instance.fields.instance)(key), (instance) => Effect.asVoid(server.activate({ instance }))) });
        }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Notices };
