import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { Server } from '@rasm/mcp/server';
import { Array, Context, Data, DateTime, Effect, HashMap, HashSet, Layer, Option, Record, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { InterfaceIndex } from '#/handle/interface-index';
import type { TargetState } from '#/handle/target-state';
import { Target } from '#/target';

// --- [TYPES] ---------------------------------------------------------------------------

interface Application {
    readonly name: Option.Option<string>;
    readonly url: Option.Option<URL>;
    readonly unresponsive: Option.Option<InstanceEvent['at']>;
}
const { change: Change } = InstanceEvent.fields;
const ContainerKind = InterfaceElement.cases.container.fields.kind;
const Notice = Schema.JsonObject.pipe(Schema.decodeTo(Schema.toCodecJson(Schema.Struct({ application: Schema.String, ...Struct.pick(InstanceEvent.fields, ['instance', 'change']), unresponsiveSince: Schema.OptionFromOptionalKey(Schema.DateTimeUtcFromString) }))));

class Known extends Data.Class<{ readonly applications: HashMap.HashMap<Instance['instance'], Application>; readonly targets: readonly TargetState[] }> {
    observe({ instance, at, change }: InstanceEvent) {
        const { applications } = this;
        const write = (update: (each: Application) => Application) => HashMap.modifyAt(applications, instance, (found) => Option.some(update(Option.getOrElse(found, () => ({ name: Option.none(), url: Option.none(), unresponsive: Option.none() })))));
        const next = Change.matchOrElse(
            change,
            {
                started: ({ name, identifier, url }) => write((each) => ({ ...each, name: Option.orElse(Option.fromUndefinedOr(name ?? identifier), () => each.name), url: Option.orElse(Option.fromUndefinedOr(url), () => each.url) })),
                status: ({ status }) => write((each) => ({ ...each, unresponsive: status._tag === 'unresponsive' ? Option.orElse(each.unresponsive, () => Option.some(at)) : Option.none() })),
                exited: ({ termination }) => (termination.reportPending === true ? HashMap.modify(applications, instance, Struct.assign({ unresponsive: Option.none() })) : HashMap.remove(applications, instance)),
            },
            () => applications,
        );
        return new Known({ ...this, applications: next });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isWindow = Schema.is(ContainerKind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt']));
const isDialog = Schema.is(ContainerKind.pick(['dialog', 'sheet', 'prompt']));
const encodeNotice = Schema.encodeEffect(Notice);

// --- [COMPOSITION] ---------------------------------------------------------------------

const notices = Layer.effectDiscard(
    Effect.gen(function* () {
        const [{ changes, running }, served] = yield* Effect.all([AutomationClient, Server]);
        const stream = changes.pipe(
            Stream.map((event): InstanceEvent | readonly TargetState[] => event),
            Stream.merge(Stream.changes(served.states(Target))),
            Stream.mapAccum(
                () => new Known({ applications: HashMap.empty(), targets: [] }),
                (before, received) => {
                    const after = 'sequence' in received ? before.observe(received) : new Known({ ...before, targets: received });
                    return [after, 'sequence' in received ? [{ event: received, before, after }] : []] as const;
                },
            ),
            Stream.mapEffect(
                Effect.fnUntraced(function* ({ event, before, after }) {
                    const { instance, change } = event;
                    const live = Record.get(Instance.byInstance(yield* SubscriptionRef.get(running)), instance);
                    const known = HashMap.get(before.applications, instance);
                    const now = HashMap.get(after.applications, instance);
                    const stalled = Option.flatMap(known, Struct.get('unresponsive'));
                    const name = Option.firstSomeOf([Option.flatMap(known, Struct.get('name')), Option.map(live, (each) => each.name ?? each.identifier)]);
                    const url = Option.firstSomeOf([Option.map(live, Struct.get('url')), Option.flatMap(now, Struct.get('url')), Option.flatMap(known, Struct.get('url'))]);
                    const notice = yield* Effect.orDie(encodeNotice({ application: Option.getOrElse(name, () => instance), instance, change, unresponsiveSince: Change.isAnyOf(['status', 'reported', 'sampled'])(change) ? stalled : Option.none() }));
                    return { event, before, url: Option.getOrUndefined(url), isStalled: Option.isSome(stalled), notice };
                }),
            ),
        );
        yield* served.events({
            stream,
            route: ({ event: { instance, sequence, at, change }, before: { applications, targets }, url, isStalled, notice }, state) => {
                const target = Context.get(state, Target);
                const isTarget = HashSet.has(target.holding, instance);
                const read = state.pipe(
                    Context.get(InterfaceIndex.Last),
                    Option.filter((held) => held.instance === instance),
                );
                const isRead = (container: number) =>
                    Option.exists(read, ({ snapshots }) =>
                        snapshots.pipe(
                            HashMap.get(container),
                            Option.exists((snapshot) => sequence <= snapshot.sequence),
                        ),
                    );
                const notify = ({ otherAgent = false, ...kept }: { readonly key?: string; readonly state?: Context.Context<never>; readonly otherAgent?: boolean } = {}) =>
                    Option.some({ ...Struct.pick(kept, ['state']), notice: { event: { ...notice, ...(otherAgent && { otherAgent }) }, ...Struct.pick(kept, ['key']) } });
                const whenStalled = () => (isStalled ? notify() : Option.none());
                const changed = Change.matchOrElse(
                    {
                        opened: ({ container, kind }) => (isDialog(kind) || (isWindow(kind) && !isRead(container)) ? notify(isDialog(kind) ? { key: `${instance}/${container}` } : {}) : Option.none()),
                        closed: ({ _tag, container, kind, front }) => {
                            const facts = [_tag, DateTime.formatIso(at), ...Array.fromNullishOr(front)];
                            const next = Option.match(read, { onNone: () => state, onSome: (held) => Context.add(state, InterfaceIndex.Last, Option.some(held.close({ sequence, ref: container, facts }))) });
                            const isShown = (isDialog(kind) || (isTarget && (isWindow(kind) || front !== undefined))) && !isRead(container);
                            const drivesFront = ({ holds }: TargetState) => holds.some((each) => applications.pipe(HashMap.get(each.instance), Option.flatMap(Struct.get('name')), Option.contains(front)));
                            const otherAgent = front !== undefined && Array.countBy(targets, drivesFront) > (drivesFront(target) ? 1 : 0);
                            return isShown ? notify({ state: next, otherAgent }) : Option.some({ state: next });
                        },
                        prompting: ({ container }) => notify({ key: `${instance}/${container}` }),
                        consenting: () => notify(),
                        hidden: () => (isTarget && !targets.some(({ holds }) => holds.some((each) => each._tag === 'launching' && each.instance === instance)) ? notify() : Option.none()),
                        status: ({ status }) => (isStalled === (status._tag === 'unresponsive') ? Option.none() : notify({ key: instance })),
                        announced: () => (isTarget ? notify() : Option.none()),
                        reported: whenStalled,
                        sampled: whenStalled,
                        exited: ({ termination }) => {
                            const isPending = termination.reportPending === true;
                            const isQuitting = target.quitting(instance);
                            const isExpected = isQuitting && termination._tag === 'status' && termination.status === 0 && !isPending && termination.report === undefined;
                            const next = isPending ? state : Context.add(state, Target, target.without([instance]));
                            return isExpected ? Option.some({ state: next }) : notify({ state: next, key: instance, otherAgent: !isQuitting && targets.some((each) => each.quitting(instance)) });
                        },
                    },
                    () => Option.none(),
                );
                return target.attaches({ instance, url }) ? changed(change) : Option.none();
            },
        });
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { notices };
