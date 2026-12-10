import { assert, it } from '@effect/vitest';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Target } from '@rasm/automation-tools/target';
import { Event } from '@rasm/macos-automation/application/event';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Server } from '@rasm/mcp/server';
import { DateTime, Effect, HashSet, Option, PubSub, Schema, Stream, SubscriptionRef } from 'effect';
import { Fixtures } from '#/fixtures';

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
const state = Server.Handle.use((handle) => handle.get(Target));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('reports NoTarget before an application was attached, including names of currently shown applications', () =>
    Effect.gen(function* () {
        const { run } = yield* fixture();
        const { value } = yield* run(Target.current.pipe(Effect.flip, Effect.scoped));
        assert.deepStrictEqual('reason' in value ? value.reason : undefined, { _tag: 'NoTarget', next: 'applications', showing: ['Sketchbook'] });
        assert.strictEqual('subject' in value ? value.subject : undefined, 'target');
    }),
);

it.effect('restores the earlier target and opened set after the replacement watch fails', () =>
    Effect.gen(function* () {
        const replacement = Instance.fields.instance.make('321@654');
        const refused = AutomationError.of({ _tag: 'NotOpen' }, 'replacement');
        const { run } = yield* fixture({ client: { watch: ({ instance }) => (instance === replacement ? refused : Effect.succeed(live)) } });
        yield* run(Target.set({ row, instance: live.instance }));
        const { value } = yield* run(Effect.flip(Target.set({ row, instance: replacement })));
        assert.deepStrictEqual('reason' in value && 'subject' in value ? [value.reason._tag, value.subject] : undefined, ['NotOpen', 'replacement']);
        const current = yield* run(Effect.scoped(Target.current));
        assert.deepStrictEqual([current.value.row.name, current.value.live.instance], ['Sketchbook', live.instance]);
        const restored = yield* run(state);
        assert.deepStrictEqual(restored.value.held, Option.some({ bundle: row.url.href, instance: live.instance }));
        assert.deepStrictEqual(restored.value.opened, HashSet.make(live.instance));
    }),
);

it.effect('releases a scoped Using hold without discarding the attached target', () =>
    Effect.gen(function* () {
        const { run } = yield* fixture();
        yield* run(Target.set({ row, instance: live.instance }));
        const { value } = yield* run(Target.hold([Target.Hold.Using({ instance: live.instance })]).pipe(Effect.andThen(state), Effect.scoped));
        assert.deepStrictEqual(value.holds, [Target.Hold.Using({ instance: live.instance })]);
        const after = yield* run(state);
        assert.deepStrictEqual(after.value.holds, []);
        assert.deepStrictEqual(after.value.holding, HashSet.make(live.instance));
    }),
);

it.effect('a quitting hold is retained after the process disappears rather than letting another call reopen it', () =>
    Effect.gen(function* () {
        const { run, running } = yield* fixture();
        yield* run(Target.set({ row, instance: live.instance }));
        const { value } = yield* run(
            Effect.gen(function* () {
                yield* Target.hold([Target.Hold.Quitting({ instance: live.instance })]).pipe(Effect.andThen(SubscriptionRef.set(running, [])), Effect.scoped);
                return yield* state;
            }),
        );
        assert.strictEqual(value.quitting(live.instance), true);
        assert.deepStrictEqual(value.holding, HashSet.make(live.instance));
    }),
);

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

it.effect('watches an attached but untargeted application passively before promoting it to active', () =>
    Effect.gen(function* () {
        const { run, watches } = yield* fixture();
        yield* run(Target.find('Sketchbook'));
        const passive = yield* SubscriptionRef.changes(watches).pipe(
            Stream.filter((seen) => seen.some(({ mode }) => mode === 'passive')),
            Stream.runHead,
        );
        assert.deepStrictEqual(passive, Option.some([{ instance: live.instance, mode: 'passive' }]));
        yield* run(Target.set({ row, instance: live.instance }));
        const active = yield* SubscriptionRef.changes(watches).pipe(
            Stream.filter((seen) => seen.some(({ mode }) => mode === 'active')),
            Stream.runHead,
        );
        assert.deepStrictEqual(
            Option.map(active, (seen) => seen.map(({ mode }) => mode)),
            Option.some(['passive', 'active']),
        );
    }),
);

it.effect('reconciles a restored handle whose formerly targeted process is gone at server startup', () =>
    Effect.gen(function* () {
        const gone = Instance.fields.instance.make('321@654');
        const held = { bundle: row.url.href, instance: gone };
        const restored = { handle: '019b76da-a800-7000-8000-000000000123', body: Server.HandleStore.Record.make({ state: { [Target.key]: { held, named: row.url.href, attached: [row.url.href], seen: [held], opened: [gone] } }, dropped: 0, notices: [], calls: 2, running: [] }) };
        const { run, states } = yield* fixture({ restored });
        yield* states(Target).pipe(
            Stream.filter((targets) => targets.some(({ held: target, opened }) => Option.isNone(target) && !HashSet.has(opened, gone))),
            Stream.runHead,
        );
        const { value, result } = yield* run(state);
        assert.deepStrictEqual([value.held, value.named, value.opened], [Option.none(), Option.some(row.url.href), HashSet.empty()]);
        const decoded = yield* Schema.decodeUnknownEffect(Schema.Struct({ notices: Schema.Struct({ application: Schema.String, instance: Instance.fields.instance, change: Schema.TaggedStruct('gone', {}) }).pipe(Schema.Array, Schema.Array) }))(result.structuredContent);
        assert.deepStrictEqual(decoded.notices, [[{ application: 'Sketchbook', instance: gone, change: { _tag: 'gone' } }]]);
    }),
);
