import { assert, it } from '@effect/vitest';
import { assertFailure, assertInstanceOf, assertNone, assertSome } from '@effect/vitest/utils';
import { AutomationToolsError } from '@rasm/automation-tools/errors';
import { Target } from '@rasm/automation-tools/target';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import type { Handle } from '@rasm/mcp/handle';
import { Array, Deferred, Effect, Fiber, Layer, Option, Record, Ref, Result, Stream, Struct, SubscriptionRef } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { FakeApplication } from '#/fake-application';

// --- [VALUES] --------------------------------------------------------------------------

const current = Effect.scoped(Target.use(Struct.get('current')));
const currentTarget = Target.use(Struct.get('currentOption'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const using = (id: Instance['instance']) => Target.use(({ lease }) => lease([{ _tag: 'using', instance: id }]));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, installation, instance, open, window, withSupervisor } = FakeApplication;

const target = Target.use(({ set }) => set(installation, instance.instance));
const unwatched = Instance.make({ instance: instance.instance, identifier: installation.identifier, name: installation.name, url: installation.url, state: instance.state, listeningPorts: Result.succeed([]) });

const application = (name: string, fields: Partial<Installation> = {}) => Installation.make({ url: new URL(`file:///Applications/${name}.app/`), identifier: `test.${name.toLowerCase()}`, name, activationPolicy: 'regular', ...fields });
const hostState = (isTroubled = false) => Target.use((service) => service.hostState([instance.instance], isTroubled));

const reopened = Effect.gen(function* () {
    const store = Layer.succeedContext(yield* Layer.build(KeyValueStore.layerMemory));
    const { handle } = yield* open({ store }).pipe(
        Effect.flatMap(({ call }) => call('applications', { action: 'open', application: instance.instance })),
        Effect.scoped,
    );
    return (options: Parameters<typeof open>[0] = {}) => open({ ...options, store, handle });
});

const runs = ({ identifier, name, url }: Installation, id: string, runningState: Pick<typeof Instance.State.cases.running.Type, 'windows' | 'statusItems'>) =>
    Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make(id), identifier, name, url, state: Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, ...runningState }) }));

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SELECTION]

it.effect('names, while no target is held, the running applications that show a window or a status item', () =>
    Effect.gen(function* () {
        const listed = { shown: installation, driven: application('Companion', { claim: Option.some({ prefixes: ['test.companion'], server: 'sketchbook', scope: 'Sketchbook' }) }), statusItem: application('StatusBar', { activationPolicy: 'accessory' }), unpresented: application('Hidden') };
        const { run, list } = yield* open({ installed: Record.values(listed) });
        yield* list([instance, runs(listed.driven, '200@1', { windows: [window] }), runs(listed.statusItem, '201@1', { windows: [], statusItems: Result.succeed(1) }), runs(listed.unpresented, '202@1', { windows: [{ ...window, presented: false }] })]);
        const { value } = yield* run(Effect.flip(current));
        assertInstanceOf(value, AutomationToolsError);
        assert.deepStrictEqual([value.subject, value.reason], ['handle', { _tag: 'NoTarget', next: 'applications open', showing: ['Sketchbook', 'StatusBar'] }]);
    }),
);

it.effect.each([
    { state: 'is gone', first: target, listed: [], status: 'not running' },
    { state: 'exited', first: target, listed: [Instance.make(Struct.assign(unwatched, { state: Instance.State.cases.exited.make({ termination: { _tag: 'status', status: 0 } }) }))], status: 'not running' },
    { state: 'failed', first: Target.use(({ find }) => find('Sketchbook')), listed: [Instance.make(Struct.assign(unwatched, { state: Instance.State.cases.failed.make({ failure: AutomationError.of({ _tag: 'undelivered' }, 'launch') }) }))], status: 'launch undelivered' },
])('refuses a target that $state, stating $status', ({ first, listed, status }) =>
    Effect.gen(function* () {
        const { run, list } = yield* open();
        yield* run(Effect.asVoid<unknown, Error, Handle | Target>(first));
        yield* list(listed);
        const { value } = yield* run(Effect.flip(current));
        assertInstanceOf(value, AutomationToolsError);
        assert.deepStrictEqual([value.subject, value.reason], ['Sketchbook', { _tag: 'NoTarget', next: 'applications open', status }]);
    }),
);

it.effect('keeps the earlier target where watching its replacement fails, and closes that one alone', () =>
    Effect.gen(function* () {
        const replacement = runs(installation, '321@654', { windows: [] });
        const refusal = AutomationError.of({ _tag: 'notOpen' }, 'replacement');
        const closed = yield* Ref.make<readonly string[]>([]);
        const { call, run, list } = yield* open({ client: { watch: ({ instance: id }) => (id === replacement.instance ? refusal : Effect.succeed(instance)), quit: ({ instance: id }) => Ref.update(closed, Array.append(id)).pipe(Effect.andThen(AutomationError.of({ _tag: 'cancelled' }, 'quit'))) } });
        yield* list([instance, replacement]);
        yield* run(target);
        assert.deepStrictEqual((yield* run(Effect.flip(Target.use(({ set }) => set(installation, replacement.instance))))).value, refusal);
        assertSome((yield* run(currentTarget)).value, { application: installation, instance: instance.instance });
        yield* call('applications', { action: 'close' });
        assert.deepStrictEqual(yield* Ref.get(closed), [instance.instance]);
    }),
);

it.effect('clears a restored target whose process is gone, and reports it gone', () =>
    withSupervisor(function* (settle) {
        const { run } = yield* (yield* reopened)({ running: [] });
        yield* settle;
        const { value, notices } = yield* run(currentTarget);
        assertNone(value);
        assert.deepStrictEqual(notices, [[{ application: 'Sketchbook', instance: instance.instance, change: { _tag: 'gone' } }]]);
    }),
);

// --- [WATCHES]

it.effect.each([
    { scope: 'the original session still held by a borrower', referenceScope: instance.referenceScope },
    { scope: 'a new session', referenceScope: '00000000-0000-4000-8000-000000000043' },
])('retires both handles before an uncertain release and ignores the old read after returning to $scope', ({ referenceScope }) =>
    withSupervisor(function* (settle) {
        const [other, entered, finish, release, answer] = yield* Effect.all([Ref.make(Option.none<string>()), Deferred.make<void>(), Deferred.make<void>(), Deferred.make<void>(), Deferred.make<void>()]);
        const watched = yield* Ref.make(instance);
        const old: InterfaceTree = { sequence: 90, elements: [container(1, 'old', { title: 'Old', children: [] })] };
        const fresh: InterfaceTree = { sequence: 1, elements: [container(1, 'new', { title: 'New', children: [] })] };
        const reads = yield* Ref.make(Deferred.succeed(entered, undefined).pipe(Effect.andThen(Deferred.await(finish)), Effect.as(old)));
        const refusal = AutomationError.of({ _tag: 'unanswered' }, 'release');
        const { run, list } = yield* open({ read: () => Effect.flatten(Ref.get(reads)), client: { watch: () => Ref.get(watched), release: () => Deferred.succeed(release, undefined).pipe(Effect.andThen(Deferred.await(answer)), Effect.andThen(refusal)) } });
        const first = (yield* run(target)).value;
        const second = (yield* run(target, other)).value;
        assert.deepStrictEqual(first.association, second.association);
        yield* settle;
        const late = yield* Effect.forkChild(run(Effect.flip(first.read())));
        yield* Deferred.await(entered);
        const releasing = yield* Effect.forkChild(run(AutomationClient.use((client) => Effect.result(client.release({ instance: instance.instance })))));
        yield* Deferred.await(release);
        assert.isFalse((yield* run(first.isAttached)).value);
        assert.isFalse((yield* run(second.isAttached, other)).value);
        yield* Deferred.succeed(answer, undefined);
        assertFailure((yield* Fiber.join(releasing)).value, refusal);
        const replacement = Instance.Watched.make(Struct.assign(instance, { referenceScope }));
        yield* Ref.set(watched, replacement);
        yield* Ref.set(reads, Effect.succeed(fresh));
        yield* list([replacement]);
        const next = (yield* run(current)).value;
        assert.strictEqual(next.connection, first.connection);
        assert.notStrictEqual(next.watch, first.watch);
        assert.deepStrictEqual((yield* run(current, other)).value.association, next.association);
        yield* run(next.read());
        const dispatch = () => Effect.die('sent a request from a retired handle');
        assert.isTrue(AutomationError.hasReason('ended')((yield* run(Effect.flip(first.request(dispatch)))).value));
        assert.isTrue(AutomationError.hasReason('ended')((yield* run(Effect.flip(second.request(dispatch)), other)).value));
        yield* Deferred.succeed(finish, undefined);
        assert.isTrue(AutomationError.hasReason('ended')((yield* Fiber.join(late)).value));
        assert.deepStrictEqual(Option.map((yield* run(next.current())).value, Struct.get('tree')), Option.some(fresh));
    }),
);

it.effect('restores the selected process on a new client without restoring the old watch', () =>
    Effect.gen(function* () {
        const store = Layer.succeedContext(yield* Layer.build(KeyValueStore.layerMemory));
        const { handle, association } = yield* Effect.scoped(
            Effect.gen(function* () {
                const { call, run } = yield* open({ store });
                const selection = yield* call('applications', { action: 'open', application: instance.instance });
                return { handle: selection.handle, association: (yield* run(current)).value.association };
            }),
        );
        const { run } = yield* open({ store, handle });
        const restored = (yield* run(current)).value;
        assert.strictEqual(restored.connection, association.connection);
        assert.strictEqual(restored.watched.referenceScope, association.referenceScope);
        assert.notStrictEqual(restored.watch, association.watch);
        assertNone((yield* run(restored.current())).value);
    }),
);

it.effect('keeps the same watch across a temporary lease, its release and a later selection', () =>
    withSupervisor(function* (settle) {
        const { run, watches } = yield* open();
        const association = AutomationClient.useSync((client) => client.watchId(instance.instance));
        yield* run(Target.use(({ find }) => find(installation.name)));
        yield* settle;
        const first = (yield* run(association)).value;
        assert.isTrue(Option.isSome(first));
        const during = yield* run(using(instance.instance).pipe(Effect.andThen(settle), Effect.andThen(association), Effect.scoped));
        yield* settle;
        assert.deepStrictEqual(during.value, first);
        assert.deepStrictEqual((yield* run(association)).value, first);
        const selected = yield* run(target);
        assertSome(first, selected.value.association);
        assert.deepStrictEqual((yield* SubscriptionRef.get(watches)).map(Struct.get('mode')), ['passive', 'active', 'passive', 'active']);
    }),
);

it.effect.each([
    { earlier: 'passive', begin: () => Target.use(({ find }) => find('Sketchbook')) },
    { earlier: 'released', begin: (watched: Effect.Effect<unknown>) => using(instance.instance).pipe(Effect.andThen(watched), Effect.scoped) },
] as const)('leaves a target watched actively where the server applies an earlier request late ($earlier), beside a process that never answers', ({ earlier, begin }) =>
    withSupervisor(function* (settle) {
        const [applied, requestStarted, late] = yield* Effect.all([SubscriptionRef.make<readonly string[]>([]), Deferred.make<void>(), Deferred.make<void>()]);
        const apply = (id: Instance['instance'], mode: string) =>
            id === instance.instance ? Effect.andThen(mode === earlier ? Effect.andThen(Deferred.succeed(requestStarted, undefined), Deferred.await(late)) : Effect.void, SubscriptionRef.update(applied, Array.append(mode))).pipe(Effect.uninterruptible) : Effect.never;
        const { run, list } = yield* open({ client: { watch: ({ instance: id, mode }) => Effect.as(apply(id, mode), instance), release: ({ instance: id }) => apply(id, 'released') } });
        yield* list([instance, runs(installation, '321@654', { windows: [] })]);
        yield* run(Effect.asVoid<unknown, Error, Handle | Target>(begin(SubscriptionRef.changes(applied).pipe(Stream.filter(Array.isReadonlyArrayNonEmpty), Stream.runHead))));
        yield* Deferred.await(requestStarted);
        const targeting = yield* Effect.forkChild(run(target));
        yield* settle;
        yield* Deferred.succeed(late, undefined);
        yield* Fiber.join(targeting);
        yield* settle;
        assertSome(Array.last(yield* SubscriptionRef.get(applied)), 'active');
    }),
);

it.effect('asks nothing more of a process that ended while its watch was unanswered, and reports no failure of that watch', () =>
    withSupervisor(function* (settle) {
        const requests = yield* Ref.make<readonly string[]>([]);
        const reply = yield* Deferred.make<typeof instance, AutomationError>();
        const { run, list } = yield* open({ client: { watch: ({ mode }) => Effect.andThen(Ref.update(requests, Array.append(mode)), Deferred.await(reply)) } });
        yield* run(Target.use(({ find }) => find('Sketchbook')));
        yield* settle;
        yield* run(Effect.scoped(Effect.andThen(using(instance.instance), settle)));
        yield* list([]);
        yield* settle;
        yield* Deferred.fail(reply, AutomationError.of({ _tag: 'absent' }, 'process'));
        yield* settle;
        const { notices } = yield* run(Effect.void);
        assert.deepStrictEqual([yield* Ref.get(requests), notices], [['passive'], []]);
    }),
);

it.effect('asks for no further watch as a watched application changes', () =>
    withSupervisor(function* (settle) {
        const { run, list, watches } = yield* open();
        yield* run(target);
        yield* settle;
        const watchesBefore = yield* SubscriptionRef.get(watches);
        yield* list([Instance.Watched.make(Struct.assign(instance, { state: Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows: [] }) }))]);
        yield* settle;
        assert.deepStrictEqual(yield* SubscriptionRef.get(watches), watchesBefore);
    }),
);

it.effect('watches an instance a call holds, and releases it once that call ends', () =>
    Effect.gen(function* () {
        const released = yield* Deferred.make<typeof instance.instance>();
        const { run, watches } = yield* open({ client: { release: ({ instance: ended }) => Effect.asVoid(Deferred.succeed(released, ended)) } });
        const watched = SubscriptionRef.changes(watches).pipe(Stream.filter(Array.isReadonlyArrayNonEmpty), Stream.runHead);
        const { value } = yield* run(using(instance.instance).pipe(Effect.andThen(watched), Effect.scoped));
        assertSome(value, [{ instance: instance.instance, mode: 'active' }]);
        assert.strictEqual(yield* Deferred.await(released), instance.instance);
    }),
);

it.effect('watches a target itself after the watch of its attachment failed, and reports that failure', () =>
    withSupervisor(function* (settle) {
        const refusal = AutomationError.of({ _tag: 'unanswered' }, 'watch');
        const replies = yield* Ref.make([Effect.fail(refusal)]);
        const { run } = yield* (yield* reopened)({
            running: [unwatched],
            client: {
                watch: () =>
                    replies.pipe(
                        Ref.modify(([reply = Effect.succeed(instance), ...rest]) => [reply, rest]),
                        Effect.flatten,
                    ),
            },
        });
        yield* settle;
        const { value, notices } = yield* run(current);
        assert.deepStrictEqual(value.watched, instance);
        assert.deepStrictEqual(notices, [{ application: installation.name, instance: instance.instance, change: { _tag: 'unwatched', failure: refusal.message } }]);
    }),
);

it.effect('waits for the first watch of a restored target, and fails where the process exits before it', () =>
    Effect.gen(function* () {
        const [watched, release] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        const { run, list } = yield* (yield* reopened)({ running: [unwatched], client: { watch: () => Deferred.succeed(watched, undefined).pipe(Effect.andThen(Deferred.await(release)), Effect.as(instance)) } });
        const waiting = yield* Effect.forkChild(run(Effect.flip(current)));
        yield* Deferred.await(watched);
        yield* list([]);
        const { value } = yield* Fiber.join(waiting);
        assertInstanceOf(value, AutomationToolsError);
        assert.deepStrictEqual([value.subject, value.reason], [instance.instance, { _tag: 'WatchEnded' }]);
        yield* Deferred.succeed(release, undefined);
    }),
);

// --- [CONDITIONS]

it.effect.each([
    { session: 'is ordinary', loginSession: AutomationRpcs.LoginSession.make({ onConsole: true, locked: false, asleep: false }), expected: {} },
    { session: 'has no reported lock state', loginSession: AutomationRpcs.LoginSession.make({ onConsole: true, asleep: false }), expected: {} },
    { session: 'has secure input without a known owner', loginSession: AutomationRpcs.LoginSession.make({ onConsole: true, asleep: false, secureInput: {} }), expected: { session: { onConsole: true, asleep: false, secureInput: {} } } },
    { session: 'is locked', loginSession: AutomationRpcs.LoginSession.make({ onConsole: true, locked: true, asleep: false }), expected: { session: { onConsole: true, locked: true, asleep: false } } },
])('states what departs from an ordinary session where it $session', ({ loginSession, expected }) =>
    Effect.gen(function* () {
        const { run } = yield* open({ session: loginSession });
        assert.deepStrictEqual<unknown>((yield* run(hostState())).value, expected);
    }),
);

it.effect.each([
    { trouble: 'a call reports trouble', status: { _tag: 'responding' }, troubled: true },
    { trouble: 'the target stopped responding', status: { _tag: 'unresponsive', thread: 'running', source: 'accessibility' }, troubled: false },
] as const)('states the pressure on the machine where $trouble', ({ status, troubled }) =>
    Effect.gen(function* () {
        const pressure = { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 18 }, thermal: 'kOSThermalPressureLevelHeavy', loadAdvisory: { user: 'kIOSystemLoadAdvisoryLevelBad' }, lowPowerMode: true } as const;
        const { run, list } = yield* open({ pressure: Effect.succeed(pressure) });
        yield* list([Instance.Watched.make(Struct.assign(instance, { state: Instance.State.cases.running.make({ active: true, status, windows: [window] }) }))]);
        assert.deepStrictEqual((yield* run(hostState(troubled))).value, { pressure: Result.succeed(pressure) });
    }),
);
