import type { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { Server } from '@rasm/mcp/server';
import { Array, Context, Data, DateTime, Effect, HashMap, HashSet, Layer, Option, Schema, Stream, Struct } from 'effect';
import { ApplicationInterface } from '#/application-interface';
import { ShownImages } from '#/shown-images';
import { TargetState } from '#/target-state';

// --- [TYPES] ---------------------------------------------------------------------------

interface Application {
    readonly name: Option.Option<string>;
    readonly url: Option.Option<URL>;
    readonly unresponsive: Option.Option<InstanceEvent['at']>;
}
const { change: Change } = InstanceEvent.fields;
const Notice = Schema.JsonObject.pipe(Schema.decodeTo(Schema.toCodecJson(Schema.Struct({ application: Schema.String, ...Struct.pick(InstanceEvent.fields, ['instance', 'change']), unresponsiveSince: Schema.OptionFromOptionalKey(Schema.DateTimeUtcFromString) }))));

class NoticeState extends Data.Class<{ readonly applications: HashMap.HashMap<Instance['instance'], Application>; readonly targets: readonly TargetState[] }> {
    observe({ instance, at, change }: InstanceEvent) {
        const { applications } = this;
        const updateApplication = (update: (each: Application) => Application) => HashMap.modifyAt(applications, instance, (entry) => Option.some(update(Option.getOrElse(entry, () => ({ name: Option.none(), url: Option.none(), unresponsive: Option.none() })))));
        const next = Change.matchOrElse(
            change,
            {
                started: ({ name, identifier, url }) => updateApplication((each) => ({ ...each, name: Option.orElse(Option.fromUndefinedOr(name ?? identifier), () => each.name), url: Option.orElse(Option.fromUndefinedOr(url), () => each.url) })),
                status: ({ status }) => updateApplication((each) => ({ ...each, unresponsive: status._tag === 'unresponsive' ? Option.orElse(each.unresponsive, () => Option.some(at)) : Option.none() })),
                exited: ({ termination }) => (termination.reportPending === true ? HashMap.modify(applications, instance, Struct.assign({ unresponsive: Option.none() })) : HashMap.remove(applications, instance)),
            },
            () => applications,
        );
        return new NoticeState({ ...this, applications: next });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDialog = Schema.is(InterfaceElement.cases.container.fields.kind.pick(['dialog', 'sheet', 'prompt']));
const encodeNotice = Schema.encodeEffect(Notice);

// --- [COMPOSITION] ---------------------------------------------------------------------

const notices = Layer.effectDiscard(
    Effect.gen(function* () {
        const [client, server] = yield* Effect.all([AutomationClient, Server]);
        const stream = client.events.pipe(
            Stream.map((event): InstanceEvent | readonly TargetState[] => event),
            Stream.merge(Stream.changes(server.states(TargetState.Current))),
            Stream.mapAccum(
                () => new NoticeState({ applications: HashMap.empty(), targets: [] }),
                (before, received) => {
                    const after = 'sequence' in received ? before.observe(received) : new NoticeState({ ...before, targets: received });
                    return [after, 'sequence' in received ? [{ event: received, before, after }] : []] as const;
                },
            ),
            Stream.mapEffect(
                Effect.fnUntraced(function* ({ event, before, after }) {
                    const { instance, change } = event;
                    const live = Option.flatMap(yield* Effect.option(client.instances.get), (listed) => listed.get(instance));
                    const applicationBefore = HashMap.get(before.applications, instance);
                    const applicationAfter = HashMap.get(after.applications, instance);
                    const unresponsiveSince = Option.flatMap(applicationBefore, Struct.get('unresponsive'));
                    const name = Option.firstSomeOf([Option.flatMap(applicationBefore, Struct.get('name')), Option.map(live, (each) => each.name ?? each.identifier)]);
                    const url = Option.firstSomeOf([Option.map(live, Struct.get('url')), Option.flatMap(applicationAfter, Struct.get('url')), Option.flatMap(applicationBefore, Struct.get('url'))]);
                    const notice = yield* Effect.orDie(encodeNotice({ application: Option.getOrElse(name, () => instance), instance, change, unresponsiveSince: Change.isAnyOf(['status', 'reported', 'sampled'])(change) ? unresponsiveSince : Option.none() }));
                    return { event, before, url: Option.getOrUndefined(url), wasUnresponsive: Option.isSome(unresponsiveSince), notice };
                }),
            ),
        );
        yield* server.deliver(stream, ({ event: { instance, sequence, at, change }, before: { applications, targets }, url, wasUnresponsive, notice }, state) => {
            const target = Context.get(state, TargetState.Current);
            const isTarget = HashSet.has(target.leased, instance);
            const outline = state.pipe(
                Context.get(ApplicationInterface.Current),
                Option.filter((current) => current.instance === instance),
            );
            const isRead = (container: number) =>
                Option.exists(outline, ({ containerReads }) =>
                    containerReads.pipe(
                        HashMap.get(container),
                        Option.exists((snapshot) => sequence <= snapshot.sequence),
                    ),
                );
            const notify = ({ otherAgent = false, ...options }: { readonly key?: string; readonly state?: Context.Context<never>; readonly otherAgent?: boolean } = {}) =>
                Option.some({ ...Struct.pick(options, ['state']), notice: { event: { ...notice, ...(otherAgent && { otherAgent }) }, ...Struct.pick(options, ['key']) } });
            const whenUnresponsive = () => (wasUnresponsive ? notify() : Option.none());
            const changed = Change.matchOrElse(
                {
                    opened: ({ container, kind }) => (isDialog(kind) || (InterfaceOutline.Kinds.isWindow(kind) && !isRead(container)) ? notify(isDialog(kind) ? { key: `${instance}/${container}` } : {}) : Option.none()),
                    closed: ({ _tag, container, kind, front }) => {
                        const facts = [_tag, DateTime.formatIso(at), ...Array.fromNullishOr(front)];
                        const next = Option.match(outline, { onNone: () => state, onSome: (current) => Context.add(state, ApplicationInterface.Current, Option.some(current.close({ sequence, ref: container, facts }))) });
                        const isShown = (isDialog(kind) || (isTarget && (InterfaceOutline.Kinds.isWindow(kind) || front !== undefined))) && !isRead(container);
                        const drivesFront = ({ leases }: TargetState) => leases.some((each) => applications.pipe(HashMap.get(each.instance), Option.flatMap(Struct.get('name')), Option.contains(front)));
                        const otherAgent = front !== undefined && Array.countBy(targets, drivesFront) > (drivesFront(target) ? 1 : 0);
                        return isShown ? notify({ state: next, otherAgent }) : Option.some({ state: next });
                    },
                    prompting: ({ container }) => notify({ key: `${instance}/${container}` }),
                    consenting: () => notify(),
                    hidden: () => (isTarget && !targets.some((each) => each.hasLease('launching', instance)) ? notify() : Option.none()),
                    status: ({ status }) => (wasUnresponsive === (status._tag === 'unresponsive') ? Option.none() : notify({ key: instance })),
                    announced: () => (isTarget ? notify() : Option.none()),
                    reported: whenUnresponsive,
                    sampled: whenUnresponsive,
                    exited: ({ termination }) => {
                        const isPending = termination.reportPending === true;
                        const isQuitting = target.hasLease('quitting', instance);
                        const isExpected = isQuitting && termination._tag === 'status' && termination.status === 0 && !isPending && termination.report === undefined;
                        const { images } = Context.get(state, ShownImages.Current);
                        const next = state.pipe(
                            Context.add(TargetState.Current, target.removeInstances([instance])),
                            Context.add(ApplicationInterface.Current, Option.filter(Context.get(state, ApplicationInterface.Current), (each) => each.instance !== instance)),
                            Context.add(ShownImages.Current, new ShownImages({ images: images.filter((each) => each.instance !== instance) })),
                        );
                        return isExpected ? Option.some({ state: next }) : notify({ state: next, key: instance, otherAgent: !isQuitting && targets.some((each) => each.hasLease('quitting', instance)) });
                    },
                },
                () => Option.none(),
            );
            return target.isAttached({ instance, url }) ? changed(change) : Option.none();
        });
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { notices };
