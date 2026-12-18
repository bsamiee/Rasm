import { assert, it } from '@effect/vitest';
import { AutomationToolsError } from '@rasm/automation-tools/errors';
import { Applications } from '@rasm/automation-tools/handlers/applications';
import { Target } from '@rasm/automation-tools/target';
import { Tools } from '@rasm/automation-tools/tools';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Server } from '@rasm/mcp/server';
import { Array, Deferred, Effect, Fiber, Option, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { Fixtures } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, fixture, live, row, tree } = Fixtures;

// --- [OPERATIONS] ----------------------------------------------------------------------

const state = Server.Handle.use((handle) => handle.get(Target));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('disambiguates multi-document opens by rejecting conflicting defaults before any launch', () =>
    Effect.gen(function* () {
        const other = Struct.assign(row, { name: 'Gallery', identifier: 'test.gallery', url: new URL('file:///Applications/Gallery.app') });
        const { run } = yield* fixture({ client: { installationsOpening: ({ document }) => Effect.succeed({ installations: document.pathname.endsWith('.sketch') ? [row, other] : [other, row], unreadable: [] }) } });
        const { value } = yield* run(Effect.flip(Applications.run({ action: 'open', documents: [new URL('file:///synthetic/draft.sketch'), new URL('file:///synthetic/palette.gallery')] })));
        assert.strictEqual('_tag' in value ? value._tag : undefined, 'InvalidParams');
        assert.include(value.message, 'documents open by default in Sketchbook and Gallery');
        assert.include(value.message, 'every document opens in Sketchbook and Gallery');
    }),
);

it.effect('reopens an application when open is given the instance id of a process that quit before server restart', () =>
    Effect.gen(function* () {
        const gone = Instance.fields.instance.make('321@654');
        const relaunched = Instance.Watched.make(Struct.assign(live, { instance: Instance.fields.instance.make('777@888') }));
        const held = { bundle: row.url.href, instance: gone };
        const restored = { handle: '019b76da-a800-7000-8000-000000000456', body: Server.HandleStore.Record.make({ state: { [Target.key]: { held, named: row.url.href, attached: [row.url.href], seen: [held], opened: [gone] } }, dropped: 0, notices: [], calls: 2, running: [] }) };
        const publish = yield* Deferred.make<SubscriptionRef.SubscriptionRef<readonly Instance[]>>();
        const { run, running, states } = yield* fixture({
            restored,
            catalog: { resolve: (query) => (query === row.url.href ? Effect.succeed(row) : Effect.die(new Error(`unexpected query: ${query}`))) },
            client: { watch: () => Effect.succeed(relaunched) },
            launch: Effect.fnUntraced(function* ({ url }, launching) {
                assert.strictEqual(url.href, row.url.href);
                yield* SubscriptionRef.set(yield* Deferred.await(publish), [relaunched]);
                const began = { _tag: 'launched' as const, instance: relaunched.instance, identifier: relaunched.identifier, created: true };
                yield* launching(began);
                return { ...began, state: Option.some(relaunched.state), opened: Option.none(), failed: [] };
            }),
        });
        yield* Deferred.succeed(publish, running);
        yield* SubscriptionRef.set(running, []);
        yield* states(Target).pipe(
            Stream.filter((targets) => targets.some(({ held: target }) => Option.isNone(target))),
            Stream.runHead,
        );
        const { value } = yield* run(Applications.run({ action: 'open', application: gone }));
        assert.strictEqual('target' in value ? value.target : undefined, relaunched.instance);
        assert.strictEqual('launched' in value ? value.launched.created : undefined, true);
    }),
);

it.effect('preserves the newly opened target when running-process updates arrive while applications open is in progress', () =>
    Effect.gen(function* () {
        const other = Instance.Watched.make(Struct.assign(live, { instance: Instance.fields.instance.make('999@111'), identifier: 'test.other', name: 'Other', url: new URL('file:///Applications/Other.app') }));
        const handles = yield* Deferred.make<{ readonly running: SubscriptionRef.SubscriptionRef<readonly Instance[]>; readonly states: Effect.Success<ReturnType<typeof fixture>>['states'] }>();
        const { run, running, states } = yield* fixture({
            launch: Effect.fnUntraced(function* (_, launching) {
                const { running: active, states: watchStates } = yield* Deferred.await(handles);
                const push = Effect.fnUntraced(function* (rows: readonly Instance[]) {
                    const ready = yield* Deferred.make<void>();
                    const queued = yield* Effect.forkChild(
                        watchStates(Target).pipe(
                            Stream.tap(() => Deferred.succeed(ready, undefined)),
                            Stream.drop(1),
                            Stream.take(1),
                            Stream.runDrain,
                        ),
                    );
                    yield* Deferred.await(ready);
                    yield* SubscriptionRef.set(active, rows);
                    yield* Fiber.join(queued);
                });
                yield* push([other]);
                yield* push([other, live]);
                const began = { _tag: 'launched' as const, instance: live.instance, identifier: live.identifier, created: true };
                yield* launching(began);
                return { ...began, state: Option.some(live.state), opened: Option.none(), failed: [] };
            }),
        });
        yield* Deferred.succeed(handles, { running, states });
        yield* SubscriptionRef.set(running, []);
        const opened = yield* run(Applications.run({ action: 'open', application: 'Sketchbook' }));
        assert.strictEqual('target' in opened.value ? opened.value.target : undefined, live.instance);
        const after = yield* run(state);
        assert.deepStrictEqual(after.value.held, Option.some({ bundle: row.url.href, instance: live.instance }));
        assert.deepStrictEqual(Array.fromIterable(after.value.opened), [live.instance]);
        assert.deepStrictEqual(Array.fromIterable(after.value.seen), [[live.instance, row.url.href]]);
        assert.deepStrictEqual(Array.fromIterable(after.value.departed), []);
        const current = yield* run(Effect.scoped(Target.current));
        assert.strictEqual(current.value.live.instance, live.instance);
    }),
);

it.effect('the later open of the same synthetic application preempts an older incomplete launch', () =>
    Effect.gen(function* () {
        const [entered, release] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        const newer = Instance.Watched.make(Struct.assign(live, { instance: Instance.fields.instance.make('321@654') }));
        const launches = new Map([['/synthetic/first.sketch', { selected: live, held: entered.pipe(Deferred.succeed<void>(undefined), Effect.andThen(Deferred.await(release))) }]]);
        const { run, running } = yield* fixture({
            client: { watch: ({ instance }) => Effect.succeed(instance === newer.instance ? newer : live) },
            launch: Effect.fnUntraced(function* ({ documents }, launching) {
                const { selected, held } = launches.get(documents?.[0]?.pathname ?? '') ?? { selected: newer, held: Effect.void };
                const began = { _tag: 'launched' as const, instance: selected.instance, identifier: selected.identifier, created: true };
                yield* launching(began);
                yield* held;
                return { ...began, state: Option.some(selected.state), opened: Option.none(), failed: [] };
            }),
        });
        yield* SubscriptionRef.set(running, [live, newer]);
        yield* run(Effect.void);
        const older = yield* Effect.forkChild(run(Effect.flip(Applications.run({ action: 'open', application: row.name, documents: [new URL('file:///synthetic/first.sketch')] }))));
        yield* Deferred.await(entered);
        const recent = yield* run(Applications.run({ action: 'open', application: row.name, documents: [new URL('file:///synthetic/second.sketch')] }));
        yield* Deferred.succeed(release, undefined);
        const refused = yield* Fiber.join(older);
        const preempted = yield* Schema.decodeUnknownEffect(Schema.toType(AutomationToolsError))(refused.value);
        assert.deepStrictEqual(preempted.reason, { _tag: 'TargetPreempted' });
        assert.strictEqual('target' in recent.value ? recent.value.target : undefined, newer.instance);
        const current = yield* run(Effect.scoped(Target.current));
        assert.strictEqual(current.value.live.instance, newer.instance);
    }),
);

it.effect('omits false replacedOnDisk on open', () =>
    Effect.gen(function* () {
        const { run } = yield* fixture({
            read: () => Effect.succeed(tree(1, [container(1, 'main', { title: 'Notes', children: [] })])),
            launch: () => Effect.succeed({ _tag: 'launched' as const, instance: live.instance, identifier: live.identifier, created: true, replacedOnDisk: false, state: Option.some(live.state), opened: Option.none(), failed: [] }),
        });
        const opened = yield* run(Applications.run({ action: 'open', application: row.name }));
        const encoded = yield* Schema.encodeEffect(Schema.fromJsonString(Tools.applications.successSchema))(opened.value);
        assert.strictEqual(encoded.includes('replacedOnDisk'), false);
    }),
);
