import { assert, it } from '@effect/vitest';
import { Target } from '@rasm/automation-tools/target';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Server } from '@rasm/mcp/server';
import { Effect, HashSet, Option, Schema, Stream, SubscriptionRef } from 'effect';
import { Fixtures } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { fixture, live, row } = Fixtures;

// --- [OPERATIONS] ----------------------------------------------------------------------

const state = Server.Handle.use((handle) => handle.get(Target));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('reports NoTarget before an application was attached, including names of currently shown applications', () =>
    Effect.gen(function* () {
        const { run } = yield* fixture();
        const { value } = yield* run(Target.current.pipe(Effect.flip, Effect.scoped));
        assert.deepStrictEqual('reason' in value ? value.reason : undefined, { _tag: 'NoTarget', next: 'applications open', showing: ['Sketchbook'] });
        assert.strictEqual('subject' in value ? value.subject : undefined, 'handle');
    }),
);

it.effect('restores the earlier target and opened set after the replacement watch fails', () =>
    Effect.gen(function* () {
        const replacement = Instance.fields.instance.make('321@654');
        const refused = AutomationError.of({ _tag: 'NotOpen' }, 'replacement');
        const { run } = yield* fixture({ client: { watch: ({ instance }) => (instance === replacement ? refused : Effect.succeed(live)) } });
        yield* run(Target.set({ row, instance: live.instance }));
        const { value } = yield* run(Effect.flip(Target.set({ row, instance: replacement })));
        assert.deepStrictEqual(value, refused);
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
