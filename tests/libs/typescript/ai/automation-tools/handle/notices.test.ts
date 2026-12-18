import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Target } from '@rasm/automation-tools/target';
import { Event } from '@rasm/macos-automation/application/event';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { Element } from '@rasm/macos-automation/interface/element';
import { Server } from '@rasm/mcp/server';
import { DateTime, Deferred, Effect, Fiber, PubSub, Schema, SubscriptionRef } from 'effect';
import { SyntheticApplication } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, installation, instance, open, supervised, target } = SyntheticApplication;
const { Launching, Quitting } = Target.Hold;
const UNREAD: typeof Element.InterfaceTree.Type = { sequence: 1, elements: [] };

// --- [MODELS] --------------------------------------------------------------------------

const Notice = Schema.Struct({ application: Schema.String, ...Event.InstanceEvent.fields, unresponsiveSince: Schema.optionalKey(Schema.DateTimeUtcFromString) });
const decodeHeard = Schema.decodeUnknownEffect(Schema.toCodecJson(Schema.Struct({ notices: Notice.pipe(Schema.Array, Schema.optionalKey) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const held = Server.Handle.use((handle) => handle.get(Target));
const heard = ({ result }: { readonly result: { readonly structuredContent?: unknown } }) => Effect.map(decodeHeard(result.structuredContent), ({ notices = [] }) => notices);
const targeted = Effect.fnUntraced(function* (settle: Effect.Effect<void>, shown = UNREAD) {
    const { run, events, running } = yield* open({ read: (scope) => Effect.succeed(scope._tag === 'application' ? shown : { ...shown, elements: [] }) });
    const happen = (sequence: number, change: typeof Event.InstanceEvent.fields.change.Type) => PubSub.publish(events, Event.InstanceEvent.make({ instance: instance.instance, sequence, at: DateTime.makeUnsafe(sequence * 1000), change })).pipe(Effect.andThen(settle));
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

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('reports a dialog opened after the last read, and neither a window that read covers nor a toolbar', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const { happen, next } = yield* targeted(settle, { sequence: 30, elements: [container(7, 'main', { title: 'Canvas', children: [] })] });
            yield* happen(29, { _tag: 'opened', container: 7, kind: 'window', buttons: [], text: [] });
            yield* happen(31, { _tag: 'opened', container: 8, kind: 'toolbar', buttons: [], text: [] });
            yield* happen(32, { _tag: 'opened', container: 9, kind: 'dialog', title: 'Save sketch', buttons: [], text: [] });
            assert.deepStrictEqual(
                (yield* next).map(({ application, sequence, change }) => [application, sequence, change._tag]),
                [['Sketchbook', 32, 'opened']],
            );
        }),
    ),
);

it.effect('reports a prompt with a secure field even in a container the last read covers', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const prompting = { _tag: 'prompting', container: 9, kind: 'prompt', answers: [{ ref: 10, label: 'Cancel' }], secure: { ref: 11, label: 'Private field' }, text: [] } as const;
            const { happen, next } = yield* targeted(settle, { sequence: 30, elements: [container(9, 'prompt', { title: 'Account settings', children: [], kind: 'prompt' })] });
            yield* happen(29, prompting);
            assert.deepStrictEqual(
                (yield* next).map(({ sequence, change }) => [sequence, change]),
                [[29, prompting]],
            );
        }),
    ),
);

it.effect('reports hang reports and samples of a stalled application alone, each with the start of its stall, as its recovery is', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const { happen, next } = yield* targeted(settle);
            const reported = { _tag: 'reported', report: Instance.Report.make({ url: new URL('file:///synthetic/hang.ips'), kind: 'hang', date: DateTime.makeUnsafe(3000), pid: 123 }) } as const;
            const sampled = { _tag: 'sampled', report: new URL('file:///synthetic/sample.txt') } as const;
            yield* happen(2, reported);
            yield* happen(3, sampled);
            assert.deepStrictEqual(yield* next, []);

            yield* happen(4, { _tag: 'status', status: { _tag: 'unresponsive', thread: 'sleeping' } });
            yield* happen(5, { _tag: 'status', status: { _tag: 'unresponsive', thread: 'running' } });
            yield* happen(6, reported);
            yield* happen(7, sampled);
            assert.deepStrictEqual(
                (yield* next).map(({ sequence, change, unresponsiveSince }) => [sequence, change._tag, unresponsiveSince]),
                [
                    [4, 'status', undefined],
                    [6, 'reported', DateTime.makeUnsafe(4000)],
                    [7, 'sampled', DateTime.makeUnsafe(4000)],
                ],
            );

            yield* happen(8, { _tag: 'status', status: { _tag: 'responding' } });
            assert.deepStrictEqual(
                (yield* next).map(({ sequence, unresponsiveSince }) => [sequence, unresponsiveSince]),
                [[8, DateTime.makeUnsafe(4000)]],
            );
        }),
    ),
);

it.effect('reports that an application hid, except while a call launches it', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const { happen, holding, next } = yield* targeted(settle);
            assert.deepStrictEqual(yield* holding([Launching({ instance: instance.instance, name: installation.name })], happen(2, { _tag: 'hidden', hidden: true })), []);
            yield* settle;
            yield* happen(3, { _tag: 'hidden', hidden: true });
            assert.deepStrictEqual(
                (yield* next).map(({ sequence, change }) => [sequence, change]),
                [[3, { _tag: 'hidden', hidden: true }]],
            );
        }),
    ),
);

it.effect('keeps the target of a process whose crash report is pending, and reports its exit', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const { run, happen, next } = yield* targeted(settle);
            yield* happen(2, { _tag: 'exited', termination: { _tag: 'signal', signal: 11, reportPending: true } });
            assert.deepStrictEqual(
                (yield* next).map(({ sequence, change }) => [sequence, change._tag]),
                [[2, 'exited']],
            );
            assertSome((yield* run(held)).value.held, { bundle: installation.url.href, instance: instance.instance });
        }),
    ),
);

it.effect.each([
    { ended: 'nobody here quits', holds: [], expected: [2] },
    { ended: 'a call here quits', holds: [Quitting({ instance: instance.instance })], expected: [] },
])('clears the target of a process $ended, the exit reported at $expected', ({ holds, expected }) =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const { run, running, happen, holding } = yield* targeted(settle);
            const notices = yield* holding(holds, running.pipe(SubscriptionRef.set<readonly Instance[]>([]), Effect.andThen(happen(2, { _tag: 'exited', termination: { _tag: 'status', status: 0 } }))));
            assert.deepStrictEqual(
                notices.map(({ sequence }) => sequence),
                expected,
            );
            assertNone((yield* run(held)).value.held);
        }),
    ),
);
