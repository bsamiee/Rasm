import { Event } from '@rasm/macos-automation/application/event';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { Element } from '@rasm/macos-automation/interface/element';
import { Server } from '@rasm/mcp/server';
import { Array, Context, DateTime, Effect, HashMap, HashSet, Layer, Match, Option, Record, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { InterfaceIndex } from '#/handle/interface-index';
import { Target } from '#/target';

// --- [TYPES] ---------------------------------------------------------------------------

type Tracked = HashMap.HashMap<Instance['instance'], { readonly name: Option.Option<string>; readonly url: Option.Option<URL>; readonly unresponsive: Option.Option<(typeof Event.InstanceEvent.Type)['at']> }>;
interface Observed {
    readonly event: typeof Event.InstanceEvent.Type;
    readonly before: Tracked;
    readonly after: Tracked;
    readonly targets: readonly Target[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WINDOWED = Schema.is(Element.cases.container.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt']));
const DIALOG = Schema.is(Element.cases.container.fields.kind.pick(['dialog', 'sheet', 'prompt']));

// --- [MODELS] --------------------------------------------------------------------------

const Notice = Schema.JsonObject.pipe(Schema.decodeTo(Schema.toCodecJson(Schema.Struct({ application: Schema.String, ...Struct.pick(Event.InstanceEvent.fields, ['instance', 'change']), unresponsiveSince: Schema.OptionFromOptionalKey(Schema.DateTimeUtcFromString) }))));
const encodeNotice = Schema.encodeEffect(Notice);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Notices = {
    layer: Effect.gen(function* () {
        const [server, served] = yield* Effect.all([AutomationClient, Server]);
        const stream = server.changes.pipe(
            Stream.map((event): { readonly changed: Option.Option<Observed['event']>; readonly targets?: Observed['targets'] } => ({ changed: Option.some(event) })),
            Stream.merge(Stream.changes(served.states(Target)).pipe(Stream.map((targets) => ({ changed: Option.none(), targets })))),
            Stream.mapAccum(
                (): { readonly tracked: Tracked; readonly targets: Observed['targets'] } => ({ tracked: HashMap.empty(), targets: [] }),
                ({ tracked, ...held }, { changed, targets = held.targets }) =>
                    Option.match(changed, {
                        onNone: () => [{ tracked, targets }, Array.empty<Observed>()] as const,
                        onSome: (event) => {
                            const { instance, at, change } = event;
                            const write = (update: (each: HashMap.HashMap.Value<Tracked>) => HashMap.HashMap.Value<Tracked>) => HashMap.modifyAt(tracked, instance, (found) => Option.some(update(Option.getOrElse(found, () => ({ name: Option.none(), url: Option.none(), unresponsive: Option.none() })))));
                            const after = Event.InstanceEvent.fields.change.matchOrElse(
                                change,
                                {
                                    started: ({ name, identifier, url }) => write((each) => ({ ...each, name: Option.orElse(Option.fromUndefinedOr(name ?? identifier), () => each.name), url: Option.orElse(Option.fromUndefinedOr(url), () => each.url) })),
                                    status: ({ status }) => write((each) => ({ ...each, unresponsive: Instance.State.Status.isAnyOf(['unresponsive'])(status) ? Option.orElse(each.unresponsive, () => Option.some(at)) : Option.none() })),
                                    exited: ({ termination }) => (termination.reportPending === true ? HashMap.modify(tracked, instance, (each) => ({ ...each, unresponsive: Option.none() })) : HashMap.remove(tracked, instance)),
                                },
                                () => tracked,
                            );
                            return [{ tracked: after, targets }, [{ event, before: tracked, after, targets }]] as const;
                        },
                    }),
            ),
            Stream.mapEffect(
                Effect.fnUntraced(function* ({ event, ...observed }: Observed) {
                    const held = HashMap.get(observed.before, event.instance);
                    const live = Record.get(Instance.byInstance(yield* SubscriptionRef.get(server.running)), event.instance);
                    const application = Option.getOrElse(Option.firstSomeOf([Option.flatMap(held, Struct.get('name')), Option.map(live, (row) => row.name ?? row.identifier)]), () => event.instance);
                    const stalled = Option.flatMap(held, Struct.get('unresponsive'));
                    return yield* encodeNotice({ application, instance: event.instance, change: event.change, unresponsiveSince: Event.InstanceEvent.fields.change.isAnyOf(['status', 'reported', 'sampled'])(event.change) ? stalled : Option.none() }).pipe(
                        Effect.orDie,
                        Effect.map((notice) => ({ ...observed, event, stalled, notice, live })),
                    );
                }),
            ),
        );
        yield* served.events({
            stream,
            route: ({ event: { instance, sequence, at, change }, before, after, targets, stalled, notice, live }, state) => {
                const target = Context.get(state, Target);
                const known = Option.firstSomeOf([Option.map(live, Struct.get('url')), after.pipe(HashMap.get(instance), Option.flatMap(Struct.get('url'))), before.pipe(HashMap.get(instance), Option.flatMap(Struct.get('url')))]);
                const narrated = HashSet.has(target.holding, instance);
                const held = Context.get(state, InterfaceIndex.Last).pipe(Option.filter((read) => read.instance === instance));
                const stated = (container: number, reported: number) => Option.exists(held, ({ snapshots }) => HashMap.get(snapshots, container).pipe(Option.exists((read) => reported <= read.sequence)));
                const notify = (kept: { readonly key?: string; readonly state?: Context.Context<never> } = {}, extra: { readonly otherAgent?: boolean } = {}) => ({ ...Struct.pick(kept, ['state']), notice: { event: { ...notice, ...extra }, ...Struct.pick(kept, ['key']) } });
                return target.attaches({ instance, url: Option.getOrUndefined(known) })
                    ? Event.InstanceEvent.fields.change.matchOrElse(
                          change,
                          {
                              opened: ({ container, kind }) =>
                                  Match.value(kind).pipe(
                                      Match.when(DIALOG, () => notify({ key: `${instance}/${container}` })),
                                      Match.when(
                                          (each) => WINDOWED(each) && !stated(container, sequence),
                                          () => notify(),
                                      ),
                                      Match.option,
                                  ),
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
                                  const left = {
                                      state: Option.match(held, { onNone: () => state, onSome: (read) => Context.add(state, InterfaceIndex.Last, Option.some(InterfaceIndex.close(read, { sequence, ref: closing.container, facts: [closing._tag, DateTime.formatIso(at), ...Array.fromNullishOr(closing.front)] }))) }),
                                  };
                                  const shown = (DIALOG(closing.kind) || (narrated && (WINDOWED(closing.kind) || closing.front !== undefined))) && !stated(closing.container, sequence);
                                  return Option.some(shown ? notify(left, contended ? { otherAgent: true } : {}) : left);
                              },
                              prompting: ({ container }) => Option.some(notify({ key: `${instance}/${container}` })),
                              consenting: () => Option.some(notify()),
                              hidden: () => (narrated && !targets.some(({ holds }) => holds.some((each) => each._tag === 'Launching' && each.instance === instance)) ? Option.some(notify()) : Option.none()),
                              status: ({ status }) => (Option.isSome(stalled) === Instance.State.Status.isAnyOf(['unresponsive'])(status) ? Option.none() : Option.some(notify({ key: instance }))),
                              announced: () => (narrated ? Option.some(notify()) : Option.none()),
                              reported: () => (Option.isSome(stalled) ? Option.some(notify()) : Option.none()),
                              sampled: () => (Option.isSome(stalled) ? Option.some(notify()) : Option.none()),
                              exited: ({ termination }) => {
                                  const left = { state: termination.reportPending === true ? state : Context.add(state, Target, target.without([instance])) };
                                  const quitting = target.quitting(instance);
                                  const expected = quitting && termination._tag === 'status' && termination.status === 0 && termination.reportPending !== true && termination.report === undefined;
                                  return Option.some(expected ? left : notify({ ...left, key: instance }, !quitting && targets.some((each) => each.quitting(instance)) ? { otherAgent: true } : {}));
                              },
                          },
                          () => Option.none(),
                      )
                    : Option.none();
            },
        });
    }).pipe(Layer.effectDiscard),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Notices };
