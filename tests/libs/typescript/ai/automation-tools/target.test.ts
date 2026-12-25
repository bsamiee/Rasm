import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { AutomationToolsError } from '@rasm/automation-tools/errors';
import { Target } from '@rasm/automation-tools/target';
import { Host } from '@rasm/darwin/host';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { ServerHandle, ServerHandleStore } from '@rasm/mcp/server';
import { Deferred, Effect, Fiber, HashSet, Option, Record, Ref, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { SyntheticApplication } from '#/synthetic-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const state = ServerHandle.use((handle) => handle.get(Target));
const decodeUnwatched = Schema.decodeUnknownEffect(Schema.Struct({ notices: Schema.Array(Schema.Struct({ application: Schema.String, instance: Instance.fields.instance, change: Schema.TaggedStruct('unwatched', { failure: Schema.String }) })) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const { installation, instance, open, window } = SyntheticApplication;
const unwatched = Instance.make({ instance: instance.instance, identifier: installation.identifier, name: installation.name, url: installation.url, state: instance.state, listeningPorts: Result.succeed([]) });
const restored = {
    handle: '019b76da-a800-7000-8000-000000000777',
    body: ServerHandleStore.Record.make({
        state: { [Target.key]: { held: { bundle: installation.url.href, instance: instance.instance }, named: installation.url.href, attached: [installation.url.href], seen: [[instance.instance, installation.url.href]], departed: [], opened: [instance.instance] } },
        dropped: 0,
        notices: [],
        calls: 1,
        used: 0,
        running: [],
    }),
};
const application = (name: string, stated: Partial<typeof installation> = {}) =>
    ApplicationCatalog.Application.make({ url: new URL(`file:///Applications/${name}.app/`), identifier: `test.${name.toLowerCase()}`, name, product: name, channel: Option.none(), drivenBy: Option.none(), activationPolicy: 'regular', ...stated });
const runs = ({ identifier, name, url }: typeof installation, id: string, shown: Pick<typeof Instance.State.cases.running.Type, 'windows' | 'statusItems'>) =>
    Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make(id), identifier, name, url, state: Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, ...shown }) }));
const conditioned = ({ session, pressure }: { readonly session: typeof AutomationRpcs.Session.Type; readonly pressure: Host['Service']['pressure'] }, troubled = false) =>
    Effect.flatMap(Effect.all([AutomationClient, Host]), ([client, host]) => Target.condition([instance.instance], troubled).pipe(Effect.provideService(AutomationClient, { ...client, session: Effect.succeedSome(session) }), Effect.provideService(Host, { ...host, pressure })));

// --- [TESTS] ---------------------------------------------------------------------------

// --- [TARGETS]

it.effect('names, while no target is held, the running applications that show a window or a status item', () =>
    Effect.gen(function* () {
        const listed = { shown: installation, driven: application('Companion', { drivenBy: Option.some({ prefixes: ['sketchbook_'], server: 'sketchbook', scope: 'Sketchbook' }) }), statusItem: application('StatusBar', { activationPolicy: 'accessory' }), unpresented: application('Hidden') };
        const { run, running } = yield* open({ catalog: { byBundle: Effect.succeed(Record.fromIterableBy(Record.values(listed), ({ url }) => url.href)) } });
        yield* SubscriptionRef.set(running, [instance, runs(listed.driven, '200@1', { windows: [window] }), runs(listed.statusItem, '201@1', { windows: [], statusItems: Result.succeed(1) }), runs(listed.unpresented, '202@1', { windows: [{ ...window, presented: false }] })]);
        const { value } = yield* run(Target.current.pipe(Effect.flip, Effect.scoped));
        assertInstanceOf(value, AutomationToolsError);
        assert.deepStrictEqual([value.subject, value.reason], ['handle', { _tag: 'NoTarget', next: 'applications open', showing: ['Sketchbook', 'StatusBar'] }]);
    }),
);

it.effect.each([
    { state: 'is not running', listed: [], status: 'not running' },
    {
        state: 'failed',
        listed: [Instance.make({ instance: instance.instance, identifier: installation.identifier, name: installation.name, url: installation.url, state: Instance.State.cases.failed.make({ failure: AutomationError.of({ _tag: 'undelivered' }, 'launch') }), listeningPorts: Result.succeed([]) })],
        status: 'launch undelivered',
    },
])('refuses a target that $state, stating $status', ({ listed, status }) =>
    Effect.gen(function* () {
        const { run, running } = yield* open();
        yield* run(Target.find('Sketchbook'));
        yield* SubscriptionRef.set<readonly Instance[]>(running, listed);
        const { value } = yield* run(Target.current.pipe(Effect.flip, Effect.scoped));
        assertInstanceOf(value, AutomationToolsError);
        assert.deepStrictEqual([value.subject, value.reason], ['Sketchbook', { _tag: 'NoTarget', next: 'applications open', status }]);
    }),
);

it.effect('keeps the earlier target where watching its replacement fails', () =>
    Effect.gen(function* () {
        const replacement = Instance.fields.instance.make('321@654');
        const refused = AutomationError.of({ _tag: 'notOpen' }, 'replacement');
        const { run } = yield* open({ client: { watch: ({ instance: given }) => (given === replacement ? refused : Effect.succeed(instance)) } });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(Effect.flip(Target.set({ row: installation, instance: replacement })));
        assert.deepStrictEqual(value, refused);
        const current = yield* run(Effect.scoped(Target.current));
        assert.deepStrictEqual([current.value.row.name, current.value.live.instance], ['Sketchbook', instance.instance]);
        const after = yield* run(state);
        assert.deepStrictEqual(after.value.held, Option.some({ bundle: installation.url.href, instance: instance.instance }));
        assert.deepStrictEqual(after.value.opened, HashSet.make(instance.instance));
    }),
);

it.effect('releases a scoped Using hold without discarding the attached target', () =>
    Effect.gen(function* () {
        const { run } = yield* open();
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(Target.hold([Target.Hold.cases.using.make({ instance: instance.instance })]).pipe(Effect.andThen(state), Effect.scoped));
        assert.deepStrictEqual(value.holds, [Target.Hold.cases.using.make({ instance: instance.instance })]);
        const after = yield* run(state);
        assert.deepStrictEqual(after.value.holds, []);
        assert.deepStrictEqual(after.value.holding, HashSet.make(instance.instance));
    }),
);

it.effect.each([
    { left: 'still runs', listed: [instance], kept: false },
    { left: 'is gone', listed: [], kept: true },
])('keeps the hold of a quit after its call only where the process $left: $kept', ({ listed, kept }) =>
    Effect.gen(function* () {
        const { run, running } = yield* open();
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(Target.hold([Target.Hold.cases.quitting.make({ instance: instance.instance })]).pipe(Effect.andThen(SubscriptionRef.set<readonly Instance[]>(running, listed)), Effect.scoped, Effect.andThen(state)));
        assert.strictEqual(value.quitting(instance.instance), kept);
    }),
);

it.effect('watches an attached but untargeted application passively before promoting it to active', () =>
    Effect.gen(function* () {
        const { run, watches } = yield* open();
        yield* run(Target.find('Sketchbook'));
        const passive = yield* SubscriptionRef.changes(watches).pipe(
            Stream.filter((seen) => seen.some(({ mode }) => mode === 'passive')),
            Stream.runHead,
        );
        assertSome(passive, [{ instance: instance.instance, mode: 'passive' }]);
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const active = yield* SubscriptionRef.changes(watches).pipe(
            Stream.filter((seen) => seen.some(({ mode }) => mode === 'active')),
            Stream.runHead,
        );
        assertSome(
            Option.map(active, (seen) => seen.map(({ mode }) => mode)),
            ['passive', 'active'],
        );
    }),
);

it.effect('gives a target the state its application pushed last beside the facts of its watch', () =>
    Effect.gen(function* () {
        const { run, running } = yield* open();
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const pushed = Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows: [{ ...window, number: 8 }] });
        yield* SubscriptionRef.set(running, [Instance.make({ ...unwatched, state: pushed })]);
        const { value } = yield* run(Effect.scoped(Target.current));
        assert.deepStrictEqual([value.live.state, value.live.language], [pushed, instance.language]);
    }),
);

it.effect('watches a target again on the call after one whose watch failed, and reports that failure', () =>
    Effect.gen(function* () {
        const refused = AutomationError.of({ _tag: 'unanswered' }, 'watch');
        const replies = yield* Ref.make([Effect.fail(refused)]);
        const { run, running } = yield* open({
            restored,
            client: {
                watch: () =>
                    replies.pipe(
                        Ref.modify(([reply = Effect.succeed(instance), ...rest]) => [reply, rest]),
                        Effect.flatten,
                    ),
            },
        });
        yield* SubscriptionRef.set(running, [unwatched]);
        const failed = yield* run(Target.current.pipe(Effect.flip, Effect.scoped));
        assert.deepStrictEqual(failed.value, refused);
        const { value, result } = yield* run(Effect.scoped(Target.current));
        assert.strictEqual(value.live.instance, instance.instance);
        const { notices } = yield* decodeUnwatched(result.structuredContent);
        assert.deepStrictEqual(notices, [{ application: installation.name, instance: instance.instance, change: { _tag: 'unwatched', failure: refused.message } }]);
    }),
);

it.effect('waits for the first watch of a restored target, and fails where the process exits before it', () =>
    Effect.gen(function* () {
        const watched = yield* Deferred.make<void>();
        const release = yield* Deferred.make<void>();
        const { run, running } = yield* open({ restored, client: { watch: () => Deferred.succeed(watched, undefined).pipe(Effect.andThen(Deferred.await(release)), Effect.as(instance)) } });
        yield* SubscriptionRef.set(running, [unwatched]);
        const waiting = yield* Effect.forkChild(run(Target.current.pipe(Effect.flip, Effect.scoped)));
        yield* Deferred.await(watched);
        yield* SubscriptionRef.set(running, []);
        const ended = yield* Fiber.join(waiting);
        assertInstanceOf(ended.value, AutomationToolsError);
        assert.deepStrictEqual(ended.value.reason, { _tag: 'WatchEnded' });
        assert.strictEqual(ended.value.subject, unwatched.instance);
        yield* Deferred.succeed(release, undefined);
    }),
);

it.effect('clears a restored target whose process is gone, and reports it gone', () =>
    Effect.gen(function* () {
        const gone = Instance.fields.instance.make('321@654');
        const ended = { bundle: installation.url.href, instance: gone };
        const { run, states } = yield* open({
            restored: {
                handle: '019b76da-a800-7000-8000-000000000123',
                body: ServerHandleStore.Record.make({ state: { [Target.key]: { held: ended, named: installation.url.href, attached: [installation.url.href], seen: [[gone, installation.url.href]], departed: [], opened: [gone] } }, dropped: 0, notices: [], calls: 2, used: 0, running: [] }),
            },
        });
        yield* states(Target).pipe(
            Stream.filter((targets) => targets.some(({ held, opened }) => Option.isNone(held) && !HashSet.has(opened, gone))),
            Stream.runHead,
        );
        const { value, result } = yield* run(state);
        assert.deepStrictEqual([value.held, value.named, value.opened], [Option.none(), Option.some(installation.url.href), HashSet.empty()]);
        const decoded = yield* Schema.decodeUnknownEffect(Schema.Struct({ notices: Schema.Struct({ application: Schema.String, instance: Instance.fields.instance, change: Schema.TaggedStruct('gone', {}) }).pipe(Schema.Array, Schema.Array) }))(result.structuredContent);
        assert.deepStrictEqual(decoded.notices, [[{ application: 'Sketchbook', instance: gone, change: { _tag: 'gone' } }]]);
    }),
);

// --- [CONDITIONS]

it.effect('states no condition while the target responds and the session is ordinary', () =>
    Effect.gen(function* () {
        const { run } = yield* open();
        const { value } = yield* run(conditioned({ session: AutomationRpcs.Session.make({}), pressure: Effect.die(new Error('unexpected pressure read')) }));
        assert.deepStrictEqual(value, {});
    }),
);

it.effect('states what departs from an ordinary session', () =>
    Effect.gen(function* () {
        const session = AutomationRpcs.Session.make({ locked: true });
        const { run } = yield* open();
        const { value } = yield* run(conditioned({ session, pressure: Effect.die(new Error('unexpected pressure read')) }));
        assert.deepStrictEqual(value, { session });
    }),
);

it.effect.each([
    { trouble: 'a call reports trouble', status: { _tag: 'responding' }, troubled: true },
    { trouble: 'the target stopped responding', status: { _tag: 'unresponsive', thread: 'running', source: 'accessibility' }, troubled: false },
] as const)('states the pressure on the machine where $trouble', ({ status, troubled }) =>
    Effect.gen(function* () {
        const pressure = { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 18 }, thermal: 'kOSThermalPressureLevelHeavy', advisory: { user: 'kIOSystemLoadAdvisoryLevelBad' }, lowPowerMode: true } as const;
        const { run, running } = yield* open();
        yield* SubscriptionRef.set(running, [Instance.Watched.make(Struct.assign(instance, { state: Instance.State.cases.running.make({ active: true, status, windows: [window] }) }))]);
        const { value } = yield* run(conditioned({ session: AutomationRpcs.Session.make({}), pressure: Effect.succeed(pressure) }, troubled));
        assert.deepStrictEqual(value, { pressure: Result.succeed(pressure) });
    }),
);
