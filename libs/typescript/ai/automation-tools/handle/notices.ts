import { Event } from '@rasm/macos-automation/application/event';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Element } from '@rasm/macos-automation/interface/element';
import { Server } from '@rasm/mcp/server';
import { Array, Context, DateTime, Effect, HashMap, HashSet, Layer, Option, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { InterfaceIndex } from '#/handle/interface-index';
import { Target } from '#/handle/target';

// --- [TYPES] ---------------------------------------------------------------------------

type Tracked = HashMap.HashMap<
    Instance['instance'],
    {
        readonly name: Option.Option<string>;
        readonly url: Option.Option<URL>;
        readonly unresponsive: Option.Option<(typeof Event.InstanceEvent.Type)['at']>;
        readonly secure: readonly (typeof Event.InstanceEvent.fields.change.cases.prompting.Type)[];
    }
>;
interface Observed {
    readonly instance: Instance['instance'];
    readonly changed: Option.Option<typeof Event.InstanceEvent.Type>;
    readonly before: Tracked;
    readonly after: Tracked;
    readonly targets: readonly Target[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WINDOWED = Schema.is(Element.cases.container.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt']));

// --- [MODELS] --------------------------------------------------------------------------

const Notice = Schema.JsonObject.pipe(Schema.decodeTo(Schema.toCodecJson(Schema.Struct({ application: Schema.String, ...Event.InstanceEvent.fields, unresponsiveSince: Schema.OptionFromOptionalKey(Schema.DateTimeUtcFromString) }))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Notices = {
    layer: Effect.gen(function* () {
        const [server, served] = yield* Effect.all([AutomationClient, Server]);
        const stream = server.changes.pipe(
            Stream.map((event): { readonly changed: Observed['changed']; readonly targets?: Observed['targets'] } => ({ changed: Option.some(event) })),
            Stream.merge(Stream.changes(served.states(Target)).pipe(Stream.map((targets): { readonly changed: Observed['changed']; readonly targets?: Observed['targets'] } => ({ changed: Option.none(), targets })))),
            Stream.mapAccum(
                (): { readonly tracked: Tracked; readonly targets: Observed['targets'] } => ({ tracked: HashMap.empty(), targets: [] }),
                ({ tracked, ...held }, { changed, targets = held.targets }) => {
                    const write = (instance: Instance['instance'], change: (each: HashMap.HashMap.Value<Tracked>) => HashMap.HashMap.Value<Tracked>) =>
                        HashMap.modifyAt(tracked, instance, (found) => Option.some(change(Option.getOrElse(found, () => ({ name: Option.none(), url: Option.none(), unresponsive: Option.none(), secure: [] })))));
                    const observed: readonly [Tracked, readonly Observed[]] = Option.match(changed, {
                        onNone: () => [tracked, HashMap.toEntries(tracked).flatMap(([instance, { secure }]) => (Array.isReadonlyArrayNonEmpty(secure) ? [{ instance, changed, before: tracked, after: tracked, targets }] : []))],
                        onSome: ({ instance, at, change }) => {
                            const after = Event.InstanceEvent.fields.change.matchOrElse(
                                change,
                                {
                                    started: ({ name, identifier, url }) => write(instance, (each) => ({ ...each, name: Option.orElse(Option.fromUndefinedOr(name ?? identifier), () => each.name), url: Option.orElse(Option.fromUndefinedOr(url), () => each.url) })),
                                    prompting: (prompted) => (prompted.secure === undefined ? tracked : write(instance, (each) => ({ ...each, secure: [...each.secure.filter(({ container }) => container !== prompted.container), prompted] }))),
                                    closed: ({ container }) => HashMap.modify(tracked, instance, (each) => ({ ...each, secure: each.secure.filter((prompted) => prompted.container !== container) })),
                                    status: ({ status }) => write(instance, (each) => ({ ...each, unresponsive: Instance.State.Status.isAnyOf(['unresponsive'])(status) ? Option.orElse(each.unresponsive, () => Option.some(at)) : Option.none() })),
                                    exited: ({ termination }) => (termination.reportPending === true ? HashMap.modify(tracked, instance, (each) => ({ ...each, unresponsive: Option.none(), secure: [] })) : HashMap.remove(tracked, instance)),
                                },
                                () => tracked,
                            );
                            return [after, [{ instance, changed, before: tracked, after, targets }]];
                        },
                    });
                    return [{ tracked: observed[0], targets }, observed[1]] as const;
                },
            ),
            Stream.mapEffect(({ instance, before, changed, ...observed }) => {
                const held = HashMap.get(before, instance);
                const application = held.pipe(
                    Option.flatMap(Struct.get('name')),
                    Option.getOrElse(() => instance),
                );
                const stalled = Option.flatMap(held, Struct.get('unresponsive'));
                return changed.pipe(
                    Option.map((event) => Schema.encodeEffect(Notice)({ application, ...event, unresponsiveSince: Option.filter(stalled, () => Event.InstanceEvent.fields.change.isAnyOf(['status', 'reported', 'sampled'])(event.change)) })),
                    Effect.transposeOption,
                    Effect.orDie,
                    Effect.map((notice) => ({ ...observed, instance, before, changed, application, stalled, notice })),
                );
            }),
        );
        yield* served.events({
            stream,
            route: ({ instance, changed, before, after, targets, application, stalled, notice }, state) => {
                const target = Context.get(state, Target);
                const known = Option.flatMap(Option.firstSomeOf([HashMap.get(after, instance), HashMap.get(before, instance)]), Struct.get('url'));
                const attached = target.attaches({ instance, url: Option.getOrUndefined(known) });
                const narrated = HashSet.has(target.holding, instance);
                const held = Context.get(state, InterfaceIndex.Last).pipe(Option.filter((read) => read.instance === instance));
                const stated = (container: number, sequence: number) => Option.exists(held, ({ snapshots }) => HashMap.get(snapshots, container).pipe(Option.exists((read) => sequence <= read.sequence)));
                const row = after.pipe(
                    HashMap.get(instance),
                    Option.filter(() => attached),
                    Option.flatMap(({ secure }) => Array.last(secure)),
                    Option.match({
                        onNone: () => Server.RowChange.Cleared({ key: instance }),
                        onSome: ({ _tag, kind, title }) => Server.RowChange.Shown({ row: { key: instance, text: [application, _tag, kind, ...Array.fromNullishOr(title)].join(' ') } }),
                    }),
                );
                const notify = (push: boolean, { key, ...rest }: { readonly key?: string; readonly row?: typeof row; readonly state?: Context.Context<never> }, extra: { readonly otherAgent?: boolean } = {}) =>
                    Option.map(notice, (event) => ({ ...rest, notice: { event: { ...event, ...extra }, push, ...UndefinedOr.match(key, { onUndefined: () => ({}), onDefined: (each) => ({ key: each }) }) } }));
                return changed.pipe(
                    Option.filter(() => attached),
                    Option.match({
                        onNone: () => (Option.isNone(changed) ? Option.some({ row }) : Option.none()),
                        onSome: ({ sequence, at, change }) =>
                            Event.InstanceEvent.fields.change.matchOrElse(
                                change,
                                {
                                    opened: (opening) => Option.filter(notify(false, { row }), () => narrated && WINDOWED(opening.kind) && !stated(opening.container, sequence)),
                                    closed: (closing) => {
                                        const drives = ({ holds }: Target) =>
                                            holds.some((each) =>
                                                before.pipe(
                                                    HashMap.get(each.instance),
                                                    Option.flatMap(Struct.get('name')),
                                                    Option.exists((name) => name === closing.front),
                                                ),
                                            );
                                        const contended = closing.front !== undefined && Array.countBy(targets, drives) > (drives(target) ? 1 : 0);
                                        const left = Option.match(held, {
                                            onNone: () => state,
                                            onSome: (read) => Context.add(state, InterfaceIndex.Last, Option.some(InterfaceIndex.close(read, { sequence, ref: closing.container, facts: [closing._tag, DateTime.formatIso(at), ...Array.fromNullishOr(closing.front)] }))),
                                        });
                                        const shown = narrated && (WINDOWED(closing.kind) || closing.front !== undefined) && !stated(closing.container, sequence);
                                        return shown ? notify(false, { row, state: left }, contended ? { otherAgent: true } : {}) : Option.some({ row, state: left });
                                    },
                                    prompting: () => notify(true, { row }),
                                    consenting: ({ granted }) => notify(true, granted === undefined ? { row: Server.RowChange.Shown({ row: { key: instance, text: `${application} awaits Automation consent` } }) } : { row }),
                                    hidden: () => Option.filter(notify(false, { row }), () => narrated && !targets.some(({ holds }) => holds.some((each) => each._tag === 'Launching' && each.instance === instance))),
                                    status: ({ status }) => Option.filter(notify(true, { key: instance }), () => Option.isSome(stalled) !== Instance.State.Status.isAnyOf(['unresponsive'])(status)),
                                    announced: () => Option.filter(notify(false, { row }), () => narrated),
                                    reported: () => Option.filter(notify(true, { row }), () => Option.isSome(stalled)),
                                    sampled: () => Option.filter(notify(true, { row }), () => Option.isSome(stalled)),
                                    exited: ({ termination }) => {
                                        const pending = termination.reportPending === true;
                                        const left = { row, key: instance, state: pending ? state : Context.add(state, Target, target.without([instance])) };
                                        const failed = Instance.State.Termination.match(termination, { status: ({ status }) => status !== 0, signal: () => true, unread: () => true }) || pending || termination.report !== undefined || Array.isReadonlyArrayNonEmpty(termination.detail ?? []);
                                        return target.quitting(instance) ? Option.some(Struct.omit(left, ['key'])) : notify(narrated || failed, left, targets.some((each) => each.quitting(instance)) ? { otherAgent: true } : {});
                                    },
                                },
                                () => Option.none(),
                            ),
                    }),
                );
            },
            press: (key) => Effect.flatMap(Schema.decodeEffect(Instance.fields.instance)(key), (instance) => Effect.asVoid(server.activate({ instance }))),
        });
    }).pipe(Layer.effectDiscard),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Notices };
