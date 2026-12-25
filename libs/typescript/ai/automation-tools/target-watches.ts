import type { Instance } from '@rasm/macos-automation/application/instance';
import { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Server } from '@rasm/mcp/server';
import { Context, Effect, Equal, Equivalence, FiberMap, Function, HashMap, HashSet, Option, PubSub, Result, Stream, SubscriptionRef } from 'effect';
import { AutomationToolsError } from '#/errors';
import { TargetState } from '#/target-state';

// --- [TYPES] ---------------------------------------------------------------------------

type Id = Instance['instance'];
type Failure = Effect.Error<ReturnType<AutomationClient['Service']['watch']>>;
interface Watch {
    readonly mode: typeof Instance.ObservationMode.Type;
    readonly attempt: number;
}
interface Plan {
    readonly instances: Instances;
    readonly watches: HashMap.HashMap<Id, Watch & { readonly connection: number; readonly row: Instance }>;
}

class TargetWatches extends Context.Service<TargetWatches>()('@rasm/automation-tools/target-watches/TargetWatches', {
    make: Effect.gen(function* () {
        const [client, server] = yield* Effect.all([AutomationClient, Server]);
        const [plan, replies, attempts, failed, fibers] = yield* Effect.all([
            SubscriptionRef.make<Plan>({ instances: new Instances({ rows: [] }), watches: HashMap.empty() }),
            SubscriptionRef.make(HashMap.empty<Id, Watch & { readonly read: Result.Result<typeof Instance.Watched.Type, Failure> }>()),
            SubscriptionRef.make(HashMap.empty<Id, number>()),
            PubSub.unbounded<{ readonly row: Instance; readonly failure: Failure }>(),
            FiberMap.make<Id>(),
        ]);
        yield* server.events({
            stream: Stream.fromPubSub(failed),
            route: ({ row, failure }, state) => (Context.get(state, TargetState.Current).isAttached(row) ? Option.some({ notice: { event: { application: row.name ?? row.identifier, instance: row.instance, change: { _tag: 'unwatched', failure: failure.message } } } }) : Option.none()),
        });
        yield* Stream.zipLatestAll(server.states(TargetState.Current), client.instances.changes, client.connections, SubscriptionRef.changes(attempts)).pipe(
            Stream.map(([targets, instances, connection, counts]): Plan => {
                const attached = instances.running.filter((row) => targets.some((target) => target.isAttached(row)));
                return { instances, watches: HashMap.fromIterable(attached.map((row) => [row.instance, { row, connection, attempt: attemptsOf(counts, row.instance), mode: targets.some(({ leased }) => HashSet.has(leased, row.instance)) ? 'active' : 'passive' }] as const)) };
            }),
            Stream.tap((next) => SubscriptionRef.set(plan, next)),
            Stream.map(({ watches }) => HashMap.keys(watches)),
            Stream.runForEach(
                Effect.forEach(
                    (instance) =>
                        SubscriptionRef.changes(plan).pipe(
                            Stream.takeWhile(({ instances }) => instances.isRunning(instance)),
                            Stream.map((next) => HashMap.get(next.watches, instance)),
                            Stream.dropWhile(Option.isNone),
                            Stream.changesWith(sameWatch),
                            Stream.runForEach(
                                Option.match({
                                    onNone: () => client.release({ instance }).pipe(Effect.ignore({ log: 'Warn', message: `${instance}: release failed, observed until exit` }), Effect.andThen(SubscriptionRef.update(replies, HashMap.remove(instance)))),
                                    onSome: ({ row, mode, attempt }) =>
                                        client.watch({ instance, mode }).pipe(
                                            Effect.result,
                                            Effect.tap((read) => SubscriptionRef.update(replies, HashMap.set(instance, { mode, attempt, read }))),
                                            Effect.flatMap(Result.match({ onSuccess: () => Effect.void, onFailure: (failure) => PubSub.publish(failed, { row, failure }) })),
                                        ),
                                }),
                            ),
                            Effect.ensuring(Effect.all([SubscriptionRef.update(replies, HashMap.remove(instance)), SubscriptionRef.update(attempts, HashMap.remove(instance))], { discard: true })),
                            FiberMap.run(fibers, instance, { onlyIfMissing: true }),
                        ),
                    { discard: true },
                ),
            ),
            Effect.forkScoped,
        );
        return {
            reply: Effect.fnUntraced(function* (instance: Id) {
                const held = HashMap.get(yield* SubscriptionRef.get(replies), instance);
                const isRefused = Option.exists(held, ({ mode, read }) => mode === 'active' && Result.isFailure(read));
                const least = attemptsOf(yield* isRefused ? SubscriptionRef.updateAndGet(attempts, (counts) => HashMap.set(counts, instance, attemptsOf(counts, instance) + 1)) : SubscriptionRef.get(attempts), instance);
                const ended = AutomationToolsError.of({ _tag: 'WatchEnded' }, instance);
                const answers = SubscriptionRef.changes(replies).pipe(
                    Stream.map((each) =>
                        each.pipe(
                            HashMap.get(instance),
                            Option.filter(({ mode, attempt }) => mode === 'active' && attempt >= least),
                        ),
                    ),
                    Stream.filterMap(Result.fromOption(Function.constVoid)),
                    Stream.mapEffect(({ read }) => Effect.fromResult(read)),
                );
                const exits = client.exit(instance).pipe(Effect.andThen(ended), Stream.fromEffect);
                return yield* Effect.fromOption(yield* answers.pipe(Stream.merge(exits), Stream.runHead), () => ended);
            }),
        };
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const attemptsOf = (counts: HashMap.HashMap<Id, number>, instance: Id) =>
    counts.pipe(
        HashMap.get(instance),
        Option.getOrElse(() => 0),
    );
const sameWatch = Option.makeEquivalence(Equivalence.mapInput(Equal.asEquivalence<Omit<HashMap.HashMap.Value<Plan['watches']>, 'row'>>(), ({ row: _, ...watch }: HashMap.HashMap.Value<Plan['watches']>) => watch));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TargetWatches };
