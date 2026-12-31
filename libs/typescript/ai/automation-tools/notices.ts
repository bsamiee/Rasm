import type { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { Server } from '@rasm/mcp/server';
import { Array, Context, DateTime, Effect, HashMap, HashSet, Layer, Option, Schema, Stream, Struct } from 'effect';
import { ApplicationInterface } from '#/application-interface';
import { references } from '#/references';
import { ShownImages } from '#/shown-images';
import { TargetState } from '#/target-state';

// --- [TYPES] ---------------------------------------------------------------------------

type Application = { readonly name: string | undefined; readonly url: URL | undefined; readonly unresponsive: Option.Option<InstanceEvent['at']> };
type NoticeState = { readonly applications: HashMap.HashMap<Instance['instance'], Application>; readonly targets: readonly TargetState[] };

const { change: Change } = InstanceEvent.fields;
const Notice = Schema.JsonObject.pipe(Schema.decodeTo(Schema.toCodecJson(Schema.Struct({ application: Schema.String, ...Struct.pick(InstanceEvent.fields, ['instance', 'change']), unresponsiveSince: Schema.OptionFromOptionalKey(Schema.DateTimeUtcFromString) }))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDialog = Schema.is(InterfaceElement.cases.container.fields.kind.pick(['dialog', 'sheet', 'prompt']));
const encodeNotice = Schema.encodeEffect(Notice);

// --- [COMPOSITION] ---------------------------------------------------------------------

const notices = Layer.effectDiscard(
    Effect.gen(function* () {
        const [client, server] = yield* Effect.all([AutomationClient, Server]);
        const events = client.events.pipe(
            Stream.filter(client.isLive),
            Stream.mapEffect((received) => {
                const { instance, change } = received.event;
                const listed =
                    change._tag === 'exited'
                        ? Effect.succeed(Option.flatMap(client.instances.latest, (rows) => rows.get(instance)))
                        : Effect.map(
                              Effect.option(client.instances.get),
                              Option.flatMap((rows) => rows.get(instance)),
                          );
                return Effect.map(listed, (row) => ({ ...received, live: Option.getOrUndefined(row) }));
            }),
            Stream.filter((received) => client.isLive(received)),
        );
        const observe = (before: NoticeState, { live, ...received }: Stream.Success<typeof events>) => {
            const { instance, at, change } = received.event;
            const prior = Option.getOrUndefined(HashMap.get(before.applications, instance));
            const name = prior?.name ?? live?.name ?? live?.identifier;
            const url = live?.url ?? prior?.url;
            const unresponsive = prior?.unresponsive ?? Option.none();
            const keep = (entry: Application) => HashMap.set(before.applications, instance, entry);
            const applications = Change.matchOrElse(
                change,
                {
                    started: (row) => keep({ name: row.name ?? row.identifier ?? name, url: row.url ?? url, unresponsive }),
                    status: ({ status }) => keep({ name, url, unresponsive: status._tag === 'unresponsive' ? Option.orElse(unresponsive, () => Option.some(at)) : Option.none() }),
                    exited: ({ termination }) => (termination.reportPending === true ? keep({ name, url, unresponsive: Option.none() }) : HashMap.remove(before.applications, instance)),
                },
                () => before.applications,
            );
            const message = { application: name ?? instance, instance, change, unresponsiveSince: Change.isAnyOf(['status', 'reported', 'sampled'])(change) ? unresponsive : Option.none() };
            return [{ ...before, applications }, [{ ...received, before, url, wasUnresponsive: Option.isSome(unresponsive), message }]] as const;
        };
        const identities = client.instances.changes.pipe(
            Stream.map(({ running }) => running.map(Struct.pick(['instance', 'identifier', 'name', 'url']))),
            Stream.prepend([[]]),
            Stream.changes,
        );
        const attachments = Stream.zipLatest(Stream.changes(server.states(TargetState.Current)), identities);
        const attach = ({ applications }: NoticeState, [targets, rows]: Stream.Success<typeof attachments>) => {
            const known = rows.filter((row) => !HashMap.has(applications, row.instance) && targets.some((target) => target.isAttached(row)));
            return {
                targets,
                applications: HashMap.setMany(
                    applications,
                    known.map(({ instance, name, identifier, url }) => [instance, { name: name ?? identifier, url, unresponsive: Option.none() }] as const),
                ),
            };
        };
        const stream = Stream.merge(events, attachments).pipe(
            Stream.mapAccum(
                (): NoticeState => ({ applications: HashMap.empty(), targets: [] }),
                (before, received) => ('event' in received ? observe(before, received) : ([attach(before, received), []] as const)),
            ),
            Stream.mapEffect(({ message, ...received }) => Effect.map(Effect.orDie(encodeNotice(message)), (notice) => ({ ...received, notice }))),
        );
        yield* server.deliver(stream, (received, state) => {
            const {
                event: { instance, sequence, at, change },
                watch,
                before: { applications, targets },
                url,
                wasUnresponsive,
                notice,
            } = received;
            const target = Context.get(state, TargetState.Current);
            const isTarget = HashSet.has(target.leased, instance);
            const current = Context.get(state, ApplicationInterface.Current);
            const outline = Option.filter(current, (each) => target.isTarget(instance) && each.instance === instance && Option.isSome(watch) && each.watch === watch.value && each.connection === received.connection && each.referenceScope === received.referenceScope);
            const isRead = (container: number) => Option.exists(outline, (each) => each.hasRead(container, sequence));
            const notify = ({ otherAgent = false, state: next = state, ...options }: { readonly key?: string; readonly state?: Context.Context<never>; readonly otherAgent?: boolean } = {}) => {
                const selected = Context.get(next, TargetState.Current);
                const originOf = (ref: number) =>
                    Option.map(
                        Option.flatMap(outline, (each) => each.locator(ref)),
                        (locator) => ({ _tag: 'element' as const, locator }),
                    );
                const shown = references.change(change);
                return Option.some({ state: shown.length === 0 ? next : Context.add(next, TargetState.Current, selected.issue(instance, shown, { watch, originOf })), notice: { event: { ...notice, ...(otherAgent && { otherAgent }) }, ...options } });
            };
            const whenUnresponsive = () => (wasUnresponsive ? notify() : Option.none());
            const changed = Change.matchOrElse(
                {
                    opened: ({ container, kind }) => (isDialog(kind) || (InterfaceOutline.Kinds.isWindow(kind) && !isRead(container)) ? notify(isDialog(kind) ? { key: `${instance}/${container}` } : {}) : Option.none()),
                    closed: ({ _tag, container, kind, front }) => {
                        const facts = [_tag, DateTime.formatIso(at), ...Array.fromNullishOr(front)];
                        const next = Option.match(outline, { onNone: () => state, onSome: (read) => Context.add(state, ApplicationInterface.Current, Option.some(read.close({ sequence, ref: container, facts }))) });
                        const isShown = (isDialog(kind) || (isTarget && (InterfaceOutline.Kinds.isWindow(kind) || front !== undefined))) && !isRead(container);
                        const drivesFront = ({ leases }: TargetState) => leases.some((each) => Option.exists(HashMap.get(applications, each.instance), ({ name }) => name === front));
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
                        const { images, next: position } = Context.get(state, ShownImages.Current);
                        const next = state.pipe(
                            Context.add(TargetState.Current, target.removeInstances([instance])),
                            Context.add(
                                ApplicationInterface.Current,
                                Option.filter(current, (each) => each.instance !== instance),
                            ),
                            Context.add(ShownImages.Current, new ShownImages({ next: position, images: images.filter((each) => each.instance !== instance) })),
                        );
                        return isExpected ? Option.some({ state: next }) : notify({ state: next, ...(!isPending && { key: instance }), otherAgent: !isQuitting && targets.some((each) => each.hasLease('quitting', instance)) });
                    },
                },
                () => Option.none(),
            );
            return client.isLive(received) && target.isAttached({ instance, url }) ? changed(change) : Option.none();
        });
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { notices };
