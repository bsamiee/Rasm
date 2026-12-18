import { assert, it } from '@effect/vitest';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Inspect } from '@rasm/automation-tools/handlers/inspect';
import { Target } from '@rasm/automation-tools/target';
import { Action } from '@rasm/macos-automation/action';
import { Event } from '@rasm/macos-automation/application/event';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { Element } from '@rasm/macos-automation/interface/element';
import { DateTime, Deferred, Duration, Effect, Fiber, Match, Number, PubSub, Ref } from 'effect';
import { Fixtures } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, control, fixture, live, row, tree } = Fixtures;
const target = { row, live };

// --- [OPERATIONS] ----------------------------------------------------------------------

const swatches = (children: readonly ReturnType<typeof control>[]) => container(1, 'main', { title: 'Canvas', children: [control(5, 'palette', { text: 'Swatches', kind: 'collection', total: 29, children })] });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('interns a returned synthetic clipboard reference against the target process', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const payload = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'ultramarine' } });
        const { run } = yield* fixture({ client: { pasteboard: () => Effect.succeed(payload), intern: (given) => Ref.update(requests, (held) => [...held, given]).pipe(Effect.as([44])) } });
        yield* run(Target.set({ row, instance: live.instance }));
        const { value } = yield* run(Inspect.clipboard());
        assert.deepStrictEqual(value.clipboard, { locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'ultramarine' }, detectedPatterns: [], ref: 44 });
        assert.deepStrictEqual(yield* Ref.get(requests), [{ instance: live.instance, locators: ['clipboard'] }]);
    }),
);

it.effect('requests the stated row offset and returns the next index using actual rows rather than the page limit', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly (typeof Element.ReadScope.Type)[]>([]);
        const { run } = yield* fixture({
            read: (scope) =>
                Ref.update(requests, (held) => [...held, scope]).pipe(
                    Effect.as(
                        Match.value(scope._tag).pipe(
                            Match.when('application', () => tree(1, [swatches([])])),
                            Match.when('rows', () => tree(2, [swatches([control(6, 'blue', { text: 'Blue', kind: 'row' }), control(7, 'green', { text: 'Green', kind: 'row' })])])),
                            Match.orElse(() => tree(1, [])),
                        ),
                    ),
                ),
        });
        yield* run(Target.set({ row, instance: live.instance }));
        const { value } = yield* run(Inspect.run({ in: 5, from: 20 }));
        assert.deepStrictEqual('next' in value ? value.next : undefined, { in: 5, from: 22 });
        assert.deepStrictEqual('tree' in value ? value.tree.elements.map(({ ref }) => ref) : undefined, [5]);
        assert.deepStrictEqual(
            (yield* Ref.get(requests)).filter((request) => request._tag === 'rows'),
            [{ _tag: 'rows', ref: 5, from: 20, count: 20 }],
        );
    }),
);

it.effect('returns a fresh interface read immediately even if a wait was requested and no event arrives', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make(tree(1, [container(1, 'main', { title: 'Canvas', children: [] })]));
        const { run } = yield* fixture({ read: (scope) => (scope._tag === 'application' ? Ref.get(reads) : Effect.succeed(tree(0, []))) });
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(reads, tree(2, [container(1, 'main', { title: 'Canvas', children: [control(2, 'fill', { text: 'Fill' })] })]));
        const { value } = yield* run(Inspect.run({ wait: Duration.minutes(1) }));
        assert.deepStrictEqual('tree' in value ? value.tree.sequence : undefined, 2);
        assert.strictEqual('event' in value, false);
    }),
);

it.effect('re-reads an unchanged interface after a matching synthetic instance event arrives', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make(tree(1, [container(1, 'main', { title: 'Canvas', children: [] })]));
        const started = yield* Deferred.make<void>();
        const armed = yield* Ref.make(false);
        const { run, events } = yield* fixture({
            read: (scope) =>
                scope._tag === 'application'
                    ? Effect.gen(function* () {
                          const read = yield* Ref.get(reads);
                          yield* started.pipe(Deferred.succeed<void>(undefined), Effect.when(Ref.get(armed)));
                          return read;
                      })
                    : Effect.succeed(tree(0, [])),
        });
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(armed, true);
        const waiting = yield* Effect.forkChild(run(Inspect.run({ wait: Duration.seconds(20) })));
        yield* Deferred.await(started);
        yield* Ref.set(reads, tree(2, [container(1, 'main', { title: 'Canvas', children: [control(2, 'fill', { text: 'Fill' })] })]));
        const changed = Event.InstanceEvent.make({ instance: live.instance, sequence: 2, at: DateTime.makeUnsafe(2000), change: { _tag: 'focused', control: 2, kind: 'action' } });
        yield* PubSub.publish(events, changed);
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual('tree' in value ? value.tree.sequence : undefined, 2);
        assert.deepStrictEqual('event' in value ? value.event : undefined, changed);
    }),
);

it.effect('inspect with wait right after launch waits past a sequence bump with an identical tree and ignores started events', () =>
    Effect.gen(function* () {
        const canvas = container(1, 'main', { title: 'Canvas', children: [] });
        const reads = yield* Ref.make(tree(0, [canvas]));
        const started = yield* Deferred.make<void>();
        const armed = yield* Ref.make(false);
        const { run, events } = yield* fixture({
            read: (scope) =>
                scope._tag === 'application'
                    ? Effect.gen(function* () {
                          const read = yield* Ref.get(reads);
                          yield* started.pipe(Deferred.succeed<void>(undefined), Effect.when(Ref.get(armed)));
                          return read;
                      })
                    : Effect.succeed(tree(0, [])),
        });
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(reads, tree(2, [canvas]));
        yield* Ref.set(armed, true);
        const waiting = yield* Effect.forkChild(run(Inspect.run({ wait: Duration.seconds(20) })));
        yield* Deferred.await(started);
        yield* PubSub.publish(events, Event.InstanceEvent.make({ instance: live.instance, sequence: 2, at: DateTime.makeUnsafe(1000), change: { _tag: 'started', name: row.name, url: row.url } }));
        yield* Ref.set(reads, tree(3, [container(1, 'main', { title: 'Canvas', children: [control(2, 'ready', { text: 'Ready' })] })]));
        const changed = Event.InstanceEvent.make({ instance: live.instance, sequence: 3, at: DateTime.makeUnsafe(2000), change: { _tag: 'opened', container: 1, kind: 'window', title: 'Canvas', buttons: [], text: [] } });
        yield* PubSub.publish(events, changed);
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual('tree' in value ? value.tree.sequence : undefined, 3);
        assert.deepStrictEqual('event' in value ? value.event : undefined, changed);
    }),
);

it.effect('inspect with wait keeps waiting through unanswered launch reads until a subsequent wake succeeds', () =>
    Effect.gen(function* () {
        const attempts = yield* Ref.make(0);
        const entered = yield* Deferred.make<void>();
        const { run, events } = yield* fixture({
            read: (scope) =>
                scope._tag === 'application'
                    ? attempts.pipe(
                          Ref.updateAndGet(Number.increment),
                          Effect.tap(() => Deferred.succeed(entered, undefined)),
                          Effect.flatMap((attempt) => (attempt < 3 ? Effect.fail(AutomationError.of({ _tag: 'Unanswered' }, 'interface')) : Effect.succeed(tree(4, [container(1, 'main', { title: 'Canvas', children: [control(2, 'done', { text: 'Done' })] })])))),
                      )
                    : Effect.succeed(tree(0, [])),
        });
        yield* run(Target.set({ row, instance: live.instance }));
        const waiting = yield* Effect.forkChild(run(Inspect.run({ wait: Duration.seconds(20) })));
        yield* Deferred.await(entered);
        yield* PubSub.publish(events, Event.InstanceEvent.make({ instance: live.instance, sequence: 1, at: DateTime.makeUnsafe(1000), change: { _tag: 'hidden', hidden: false } }));
        const ready = Event.InstanceEvent.make({ instance: live.instance, sequence: 4, at: DateTime.makeUnsafe(2000), change: { _tag: 'opened', container: 1, kind: 'window', title: 'Canvas', buttons: [], text: [] } });
        yield* PubSub.publish(events, ready);
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual('tree' in value ? value.tree.sequence : undefined, 4);
        assert.deepStrictEqual('event' in value ? value.event : undefined, ready);
    }),
);

it.effect('scopes inspect in a known container without re-reading the full application', () =>
    Effect.gen(function* () {
        const scopes = yield* Ref.make<readonly (typeof Element.ReadScope.Type)[]>([]);
        const main = container(1, 'main', { title: 'Inbox', children: [] });
        const draft = container(2, 'draft', { title: 'New Message', children: [control(3, 'subject', { text: 'Subject', kind: 'text' })] });
        const { run } = yield* fixture({
            read: (scope) =>
                Ref.update(scopes, (held) => [...held, scope]).pipe(
                    Effect.as(
                        Match.value(scope).pipe(
                            Match.when({ _tag: 'container', ref: 2 }, () => tree(2, [draft])),
                            Match.when({ _tag: 'application' }, () => tree(1, [main, draft])),
                            Match.orElse(() => tree(1, [])),
                        ),
                    ),
                ),
        });
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(scopes, []);
        yield* run(Inspect.run({ in: 2 }));
        assert.deepStrictEqual(yield* Ref.get(scopes), [{ _tag: 'container', ref: 2 }]);
    }),
);
