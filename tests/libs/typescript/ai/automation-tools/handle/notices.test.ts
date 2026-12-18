import { assert, it } from '@effect/vitest';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Target } from '@rasm/automation-tools/target';
import { Event } from '@rasm/macos-automation/application/event';
import { Instance } from '@rasm/macos-automation/application/instance';
import { DateTime, Effect, Option, PubSub, Schema, Stream } from 'effect';
import { Fixtures } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, fixture, live, row, tree } = Fixtures;

// --- [MODELS] --------------------------------------------------------------------------

const Notice = Schema.Struct({ notices: Schema.Array(Schema.Struct({ application: Schema.String, instance: Instance.fields.instance, sequence: Schema.Int, change: Event.InstanceEvent.fields.change, unresponsiveSince: Schema.optionalKey(Schema.DateTimeUtcFromString) })).pipe(Schema.optionalKey) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const event = (sequence: number, change: typeof Event.InstanceEvent.fields.change.Type) => Event.InstanceEvent.make({ instance: live.instance, sequence, at: DateTime.makeUnsafe(sequence * 1000), change });
const sentinel = (ref: number) => container(ref, `sentinel-${ref}`, { title: 'Tool palette', children: [], kind: 'toolbar' });
const settle = ({ events, states }: Effect.Success<ReturnType<typeof fixture>>, ref: number) =>
    events.pipe(
        PubSub.publish(event(100 + ref, { _tag: 'closed', container: ref, kind: 'toolbar' })),
        Effect.andThen(
            states(InterfaceIndex.Last).pipe(
                Stream.filter((held) => held.some((each) => Option.exists(each, (read) => Option.isNone(InterfaceIndex.get(read, ref))))),
                Stream.runHead,
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('suppresses a window-open notice already covered by the interface sequence and reports a later dialog', () =>
    Effect.gen(function* () {
        const harness = yield* fixture({ read: (scope) => Effect.succeed(tree(30, scope._tag === 'application' ? [container(7, 'main', { title: 'Canvas', children: [] }), sentinel(99)] : [])) });
        const { run, events } = harness;
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read({ row, live }));
        yield* PubSub.publish(events, event(1, { _tag: 'started', name: row.name, url: row.url }));
        yield* PubSub.publish(events, event(29, { _tag: 'opened', container: 7, kind: 'window', buttons: [], text: [] }));
        yield* PubSub.publish(events, event(31, { _tag: 'opened', container: 9, kind: 'dialog', title: 'Save sketch', buttons: [], text: [] }));
        yield* settle(harness, 99);
        const { result } = yield* run(Effect.void);
        const decoded = yield* Schema.decodeUnknownEffect(Notice)(result.structuredContent);
        assert.deepStrictEqual(
            decoded.notices?.map(({ application, sequence, change }) => [application, sequence, change._tag]),
            [['Sketchbook', 31, 'opened']],
        );
    }),
);

it.effect('surfaces a secure prompting notice even for a container already seen in the interface', () =>
    Effect.gen(function* () {
        const harness = yield* fixture({ read: (scope) => Effect.succeed(tree(30, scope._tag === 'application' ? [container(9, 'prompt', { title: 'Account settings', children: [], kind: 'prompt' }), sentinel(99)] : [])) });
        const { run, events } = harness;
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read({ row, live }));
        yield* PubSub.publish(events, event(1, { _tag: 'started', name: row.name, url: row.url }));
        yield* PubSub.publish(events, event(29, { _tag: 'prompting', container: 9, kind: 'prompt', answers: [{ ref: 10, label: 'Cancel' }], secure: { ref: 11, label: 'Private field' }, text: [] }));
        yield* settle(harness, 99);
        const { result } = yield* run(Effect.void);
        const decoded = yield* Schema.decodeUnknownEffect(Notice)(result.structuredContent);
        assert.deepStrictEqual(
            decoded.notices?.map(({ sequence, change }) => [sequence, change]),
            [[29, { _tag: 'prompting', container: 9, kind: 'prompt', answers: [{ ref: 10, label: 'Cancel' }], secure: { ref: 11, label: 'Private field' }, text: [] }]],
        );
    }),
);

it.effect('a repeated unresponsive status preserves the original start time in the subsequent recovery notice', () =>
    Effect.gen(function* () {
        const harness = yield* fixture({ read: (scope) => Effect.succeed(tree(1, scope._tag === 'application' ? [sentinel(98), sentinel(99)] : [])) });
        const { run, events } = harness;
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read({ row, live }));
        yield* PubSub.publish(events, event(1, { _tag: 'started', name: row.name, url: row.url }));
        yield* PubSub.publish(events, event(2, { _tag: 'status', status: { _tag: 'unresponsive', thread: 'sleeping' } }));
        yield* PubSub.publish(events, event(3, { _tag: 'status', status: { _tag: 'unresponsive', thread: 'running' } }));
        yield* settle(harness, 98);
        const first = yield* run(Effect.void);
        const initial = yield* Schema.decodeUnknownEffect(Notice)(first.result.structuredContent);
        assert.deepStrictEqual(
            initial.notices?.map(({ sequence, change }) => [sequence, change._tag]),
            [[2, 'status']],
        );
        yield* PubSub.publish(events, event(4, { _tag: 'status', status: { _tag: 'responding' } }));
        yield* settle(harness, 99);
        const recovered = yield* run(Effect.void);
        const decoded = yield* Schema.decodeUnknownEffect(Notice)(recovered.result.structuredContent);
        assert.deepStrictEqual(
            decoded.notices?.map(({ sequence, unresponsiveSince }) => [sequence, unresponsiveSince]),
            [[4, DateTime.makeUnsafe(2000)]],
        );
    }),
);
