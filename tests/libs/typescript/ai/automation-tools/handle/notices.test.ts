import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Target } from '@rasm/automation-tools/target';
import { InstanceEvent } from '@rasm/macos-automation/application/event';
import { CrashReport, type Instance } from '@rasm/macos-automation/application/instance';
import type { InterfaceTree } from '@rasm/macos-automation/interface/element';
import { ServerHandle } from '@rasm/mcp/server';
import { DateTime, Deferred, Effect, Fiber, PubSub, Schema, Struct, SubscriptionRef } from 'effect';
import { SyntheticApplication } from '#/synthetic-application';

// --- [TYPES] ---------------------------------------------------------------------------

const { Launching, Quitting } = Target.Hold;
const Notice = Schema.Struct({ application: Schema.String, ...Struct.pick(InstanceEvent.fields, ['instance', 'change']), unresponsiveSince: Schema.optionalKey(Schema.DateTimeUtcFromString) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeNotice = Schema.decodeUnknownEffect(Schema.toCodecJson(Notice), { onExcessProperty: 'error' });
const decodeHeard = Schema.decodeUnknownEffect(Schema.Struct({ notices: Schema.Array(Schema.Unknown).pipe(Schema.optionalKey) }));
const held = ServerHandle.use((handle) => handle.get(Target));
const heard = ({ result }: { readonly result: { readonly structuredContent?: unknown } }) => Effect.flatMap(decodeHeard(result.structuredContent), ({ notices = [] }) => Effect.forEach(notices, (each) => decodeNotice(each)));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, installation, instance, open, supervised, target } = SyntheticApplication;
const UNREAD: InterfaceTree = { sequence: 1, elements: [] };
const notice = (change: (typeof Notice.Type)['change'], unresponsiveSince?: DateTime.Utc): typeof Notice.Type => ({ application: installation.name, instance: instance.instance, change, ...(unresponsiveSince !== undefined && { unresponsiveSince }) });
const targeted = Effect.fnUntraced(function* (settle: Effect.Effect<void>, shown = UNREAD) {
    const { run, events, running } = yield* open({ read: (scope) => Effect.succeed(scope._tag === 'application' ? shown : { ...shown, elements: [] }) });
    const happen = (sequence: number, change: typeof InstanceEvent.fields.change.Type) => PubSub.publish(events, InstanceEvent.make({ instance: instance.instance, sequence, at: DateTime.makeUnsafe(sequence * 1000), change })).pipe(Effect.andThen(settle));
    yield* run(Target.set({ row: installation, instance: instance.instance }));
    yield* run(InterfaceIndex.read(target));
    yield* happen(1, { _tag: 'started', name: installation.name, url: installation.url });
    const holding = Effect.fnUntraced(function* <E>(holds: Parameters<typeof Target.hold>[0], meanwhile: Effect.Effect<unknown, E>) {
        const [entered, release] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        const call = yield* Effect.forkChild(run(Target.hold(holds).pipe(Effect.andThen(Deferred.succeed(entered, undefined)), Effect.andThen(Deferred.await(release)), Effect.scoped)));
        yield* Deferred.await(entered);
        yield* settle;
        yield* meanwhile;
        yield* Deferred.succeed(release, undefined);
        return yield* call.pipe(Fiber.join, Effect.flatMap(heard));
    });
    return { run, running, happen, holding, next: Effect.flatMap(run(Effect.void), heard) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('reports a dialog opened after the last read, and neither a window that read covers nor a toolbar', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const { happen, next } = yield* targeted(settle, { sequence: 30, elements: [container(7, 'main', { title: 'Canvas', children: [] })] });
            const opened = { _tag: 'opened', container: 9, kind: 'dialog', title: 'Save sketch', buttons: [], text: [] } as const;
            yield* happen(29, { _tag: 'opened', container: 7, kind: 'window', buttons: [], text: [] });
            yield* happen(31, { _tag: 'opened', container: 8, kind: 'toolbar', buttons: [], text: [] });
            yield* happen(32, opened);
            assert.deepStrictEqual(yield* next, [notice(opened)]);
        }),
    ),
);

it.effect('reports a prompt with a secure field even in a container the last read covers', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const prompting = { _tag: 'prompting', container: 9, kind: 'prompt', answers: [{ ref: 10, label: 'Cancel' }], secure: { ref: 11, label: 'Private field' }, text: [] } as const;
            const { happen, next } = yield* targeted(settle, { sequence: 30, elements: [container(9, 'prompt', { title: 'Account settings', children: [], kind: 'prompt' })] });
            yield* happen(29, prompting);
            assert.deepStrictEqual(yield* next, [notice(prompting)]);
        }),
    ),
);

it.effect('reports hang reports and samples of a stalled application alone, each with the start of its stall, as its recovery is', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const { happen, next } = yield* targeted(settle);
            const stalled = { _tag: 'status', status: { _tag: 'unresponsive', thread: 'sleeping', source: 'accessibility' } } as const;
            const recovered = { _tag: 'status', status: { _tag: 'responding' } } as const;
            const reported = { _tag: 'reported', report: CrashReport.make({ url: new URL('file:///synthetic/hang.ips'), kind: 'hang', date: DateTime.makeUnsafe(3000), pid: 123 }) } as const;
            const sampled = { _tag: 'sampled', report: new URL('file:///synthetic/sample.txt') } as const;
            const start = DateTime.makeUnsafe(4000);
            yield* happen(2, reported);
            yield* happen(3, sampled);
            assert.deepStrictEqual(yield* next, []);

            yield* happen(4, stalled);
            yield* happen(5, { _tag: 'status', status: { _tag: 'unresponsive', thread: 'running', source: 'accessibility' } });
            yield* happen(6, reported);
            yield* happen(7, sampled);
            assert.deepStrictEqual(yield* next, [notice(stalled), notice(reported, start), notice(sampled, start)]);

            yield* happen(8, recovered);
            assert.deepStrictEqual(yield* next, [notice(recovered, start)]);
        }),
    ),
);

it.effect('reports that an application hid, except while a call launches it', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const { happen, holding, next } = yield* targeted(settle);
            const hidden = { _tag: 'hidden', hidden: true } as const;
            assert.deepStrictEqual(yield* holding([Launching({ instance: instance.instance, name: installation.name })], happen(2, hidden)), []);
            yield* settle;
            yield* happen(3, hidden);
            assert.deepStrictEqual(yield* next, [notice(hidden)]);
        }),
    ),
);

it.effect('keeps the target of a process whose crash report is pending, and reports its exit', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const { run, happen, next } = yield* targeted(settle);
            const exited = { _tag: 'exited', termination: { _tag: 'signal', signal: 11, reportPending: true } } as const;
            yield* happen(2, exited);
            assert.deepStrictEqual(yield* next, [notice(exited)]);
            assertSome((yield* run(held)).value.held, { bundle: installation.url.href, instance: instance.instance });
        }),
    ),
);

it.effect.each([
    { ended: 'nobody here quits', holds: [], reported: true },
    { ended: 'a call here quits', holds: [Quitting({ instance: instance.instance })], reported: false },
])('clears the target of a process $ended (reports exit: $reported)', ({ holds, reported }) =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const { run, running, happen, holding } = yield* targeted(settle);
            const exited = { _tag: 'exited', termination: { _tag: 'status', status: 0 } } as const;
            const notices = yield* holding(holds, running.pipe(SubscriptionRef.set<readonly Instance[]>([]), Effect.andThen(happen(2, exited))));
            assert.deepStrictEqual(notices, reported ? [notice(exited)] : []);
            assertNone((yield* run(held)).value.held);
        }),
    ),
);
