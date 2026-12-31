import { assert, it } from '@effect/vitest';
import { Target } from '@rasm/automation-tools/target';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { DateTime, Deferred, Effect, Fiber, Option, Schema, Stream, Struct } from 'effect';
import { FakeApplication } from '#/fake-application';

// --- [TYPES] ---------------------------------------------------------------------------

const Notice = Schema.Struct({ application: Schema.String, ...Struct.pick(InstanceEvent.fields, ['instance', 'change']), unresponsiveSince: Schema.optionalKey(Schema.DateTimeUtcFromString) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeNotice = Schema.decodeUnknownEffect(Schema.toCodecJson(Notice), { onExcessProperty: 'error' });
const heard = ({ notices }: { readonly notices: readonly Schema.Json[] }) => Effect.forEach(notices, (each) => decodeNotice(each));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, installation, instance, open, withSupervisor } = FakeApplication;
const UNREAD: InterfaceTree = { sequence: 1, elements: [] };

const notice = (change: (typeof Notice.Type)['change'], unresponsiveSince?: DateTime.Utc): typeof Notice.Type => ({ application: installation.name, instance: instance.instance, change, ...(unresponsiveSince !== undefined && { unresponsiveSince }) });

const targeted = Effect.fnUntraced(function* (settle: Effect.Effect<void>, { tree = UNREAD, ...options }: { readonly tree?: InterfaceTree } & NonNullable<Parameters<typeof open>[0]> = {}) {
    const application = yield* open({ read: (scope) => Effect.succeed(scope._tag === 'application' ? tree : { ...tree, elements: [] }), ...options });
    const happen = (sequence: number, change: InstanceEvent['change']) => application.publish(InstanceEvent.make({ instance: instance.instance, sequence, at: DateTime.makeUnsafe(sequence * 1000), change })).pipe(Effect.andThen(settle));
    yield* application.call('applications', { action: 'open', application: instance.instance });
    yield* happen(1, { _tag: 'started', name: installation.name, url: installation.url });
    return { ...application, happen, next: Effect.flatMap(application.run(Target.use(Struct.get('currentOption'))), ({ value, notices }) => Effect.map(heard({ notices }), (reported) => ({ target: value, reported }))) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('reports a dialog opened after the last read, and neither a window that read covers nor a toolbar', () =>
    withSupervisor(function* (settle) {
        const { happen, next } = yield* targeted(settle, { tree: { sequence: 30, elements: [container(7, 'main', { title: 'Canvas', children: [] })] } });
        const opened = { _tag: 'opened', container: 9, kind: 'dialog', title: 'Save sketch', buttons: [], text: [] } as const;
        yield* happen(29, { _tag: 'opened', container: 7, kind: 'window', buttons: [], text: [] });
        yield* happen(31, { _tag: 'opened', container: 8, kind: 'toolbar', buttons: [], text: [] });
        yield* happen(32, opened);
        assert.deepStrictEqual((yield* next).reported, [notice(opened)]);
    }),
);

it.effect('reports a prompt with a secure field even in a container the last read covers', () =>
    withSupervisor(function* (settle) {
        const prompting = { _tag: 'prompting', container: 9, kind: 'prompt', answers: [{ ref: 10, label: 'Cancel' }], secure: { ref: 11, label: 'Private field' }, text: [] } as const;
        const { happen, next } = yield* targeted(settle, { tree: { sequence: 30, elements: [container(9, 'prompt', { title: 'Account settings', children: [], kind: 'prompt' })] } });
        yield* happen(29, prompting);
        assert.deepStrictEqual((yield* next).reported, [notice(prompting)]);
    }),
);

it.effect('reports hang reports and samples of a stalled application alone, each with the start of its stall, as its recovery is', () =>
    withSupervisor(function* (settle) {
        const { happen, next } = yield* targeted(settle);
        const stalled = { _tag: 'status', status: { _tag: 'unresponsive', thread: 'sleeping', source: 'accessibility' } } as const;
        const recovered = { _tag: 'status', status: { _tag: 'responding' } } as const;
        const reported = { _tag: 'reported', report: Instance.CrashReport.make({ url: new URL('file:///synthetic/hang.ips'), kind: 'hang', date: DateTime.makeUnsafe(3000), pid: 123 }) } as const;
        const sampled = { _tag: 'sampled', report: new URL('file:///synthetic/sample.txt') } as const;
        const start = DateTime.makeUnsafe(4000);
        yield* happen(2, reported);
        yield* happen(3, sampled);
        assert.deepStrictEqual((yield* next).reported, []);

        yield* happen(4, stalled);
        yield* happen(5, { _tag: 'status', status: { _tag: 'unresponsive', thread: 'running', source: 'accessibility' } });
        yield* happen(6, reported);
        yield* happen(7, sampled);
        assert.deepStrictEqual((yield* next).reported, [notice(stalled), notice(reported, start), notice(sampled, start)]);

        yield* happen(8, recovered);
        assert.deepStrictEqual((yield* next).reported, [notice(recovered, start)]);
    }),
);

it.effect('reports that an application hid, except while a call launches it', () =>
    withSupervisor(function* (settle) {
        const [launchStarted, opened] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        const { LaunchEvent } = AutomationRpcs;
        const { call, happen, next } = yield* targeted(settle, {
            client: {
                launch: () =>
                    Stream.make(LaunchEvent.cases.launched.make({ instance: instance.instance, identifier: installation.identifier, created: true, replacedOnDisk: false })).pipe(
                        Stream.concat(Stream.fromEffectDrain(launchStarted.pipe(Deferred.succeed<void>(undefined), Effect.andThen(Deferred.await(opened))))),
                        Stream.concat(Stream.make(LaunchEvent.cases.state.make({ state: instance.state }))),
                    ),
            },
        });
        const hidden = { _tag: 'hidden', hidden: true } as const;
        const launching = yield* Effect.forkChild(call('applications', { action: 'open', application: installation.name }));
        yield* Deferred.await(launchStarted);
        yield* settle;
        yield* happen(2, hidden);
        yield* Deferred.succeed(opened, undefined);
        assert.deepStrictEqual((yield* Fiber.join(launching)).notices, []);
        yield* settle;
        yield* happen(3, hidden);
        assert.deepStrictEqual((yield* next).reported, [notice(hidden)]);
    }),
);

it.effect('clears a crashed target immediately and keeps its identity for the final exit report', () =>
    withSupervisor(function* (settle) {
        const { happen, next } = yield* targeted(settle);
        const exited = { _tag: 'exited', termination: { _tag: 'signal', signal: 11, reportPending: true } } as const;
        yield* happen(2, exited);
        assert.deepStrictEqual(yield* next, { target: Option.none(), reported: [notice(exited)] });
        const final = { _tag: 'exited', termination: { _tag: 'signal', signal: 11 } } as const;
        yield* happen(3, final);
        assert.deepStrictEqual(yield* next, { target: Option.none(), reported: [notice(final)] });
    }),
);

it.effect.each([
    { outcome: 'is interrupted by the inventory', fails: false },
    { outcome: 'fails after the pending exit', fails: true },
])('reports both exits without an obsolete close when the first watch $outcome', ({ fails }) =>
    withSupervisor(function* (settle) {
        const replacement = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('123@789'), referenceScope: '00000000-0000-4000-8000-000000000043' }));
        const reply = yield* Deferred.make<typeof instance, AutomationError>();
        const { call, run, list, publish } = yield* open({ client: { watch: (request) => (request.instance === instance.instance ? Deferred.await(reply) : Effect.succeed(replacement)) } });
        const happen = (sequence: number, change: InstanceEvent['change']) => Effect.andThen(publish(InstanceEvent.make({ instance: instance.instance, sequence, at: DateTime.makeUnsafe(sequence * 1000), change })), settle);
        const pending = { _tag: 'exited', termination: { _tag: 'signal', signal: 11, reportPending: true } } as const;
        const final = { _tag: 'exited', termination: { _tag: 'signal', signal: 11 } } as const;
        yield* run(Target.use(({ find }) => find(installation.name)));
        yield* settle;
        yield* happen(1, { _tag: 'closed', container: 9, kind: 'dialog' });
        yield* happen(2, pending);
        yield* list([Instance.make(Struct.assign(Struct.omit(instance, ['language', 'referenceScope']), { state: Instance.State.cases.exited.make({ termination: final.termination }) })), replacement]);
        yield* fails ? Deferred.fail(reply, AutomationError.of({ _tag: 'absent' }, 'watch')) : Effect.void;
        const selected = yield* run(Target.use(({ set }) => set(installation, replacement.instance)));
        yield* happen(3, final);
        assert.deepStrictEqual([...(yield* heard(selected)), ...(yield* Effect.flatMap(call('applications'), heard))], [notice(pending), notice(final)]);
        assert.isTrue((yield* run(selected.value.isAttached)).value);
    }),
);

it.effect.each([
    { ended: 'nobody here quits', quits: false, reported: true },
    { ended: 'a call here quits', quits: true, reported: false },
])('clears the target of a process $ended (reports exit: $reported)', ({ quits, reported }) =>
    withSupervisor(function* (settle) {
        const termination = { _tag: 'status', status: 0 } as const;
        const { call, list, happen, next } = yield* targeted(settle, { client: { quit: () => Effect.succeed({ state: Instance.State.cases.exited.make({ termination }) }) } });
        const closing = yield* Effect.forkChild(quits ? call('applications', { action: 'close' }) : Effect.void);
        yield* settle;
        yield* list([]);
        yield* Fiber.join(closing);
        yield* settle;
        yield* happen(2, { _tag: 'exited', termination });
        assert.deepStrictEqual(yield* next, { target: Option.none(), reported: reported ? [notice({ _tag: 'exited', termination })] : [] });
    }),
);

it.effect('reports a crash during a quit of this agent, and blames no other agent for it', () =>
    withSupervisor(function* (settle) {
        const crashed = { _tag: 'signal', signal: 11 } as const;
        const { call, list, happen } = yield* targeted(settle, { client: { quit: () => Effect.succeed({ state: Instance.State.cases.exited.make({ termination: crashed }) }) } });
        const closing = yield* Effect.forkChild(call('applications', { action: 'close' }));
        yield* settle;
        yield* happen(2, { _tag: 'exited', termination: crashed });
        yield* list([]);
        assert.deepStrictEqual(yield* Effect.flatMap(Fiber.join(closing), heard), [notice({ _tag: 'exited', termination: crashed })]);
    }),
);

it.effect('reports the exit of a process that outlived the call asked to quit it', () =>
    withSupervisor(function* (settle) {
        const { call, happen, next } = yield* targeted(settle, { client: { quit: () => AutomationError.of({ _tag: 'cancelled' }, 'quit') } });
        yield* call('applications', { action: 'close' });
        yield* settle;
        const exited = { _tag: 'exited', termination: { _tag: 'status', status: 0 } } as const;
        yield* happen(2, exited);
        assert.deepStrictEqual((yield* next).reported, [notice(exited)]);
    }),
);
