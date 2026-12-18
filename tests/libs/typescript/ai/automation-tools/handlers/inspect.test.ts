import { assert, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf, assertUndefined } from '@effect/vitest/utils';
import { AutomationToolsError } from '@rasm/automation-tools/errors';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Act } from '@rasm/automation-tools/handlers/act';
import { Inspect } from '@rasm/automation-tools/handlers/inspect';
import { Target } from '@rasm/automation-tools/target';
import { Tools } from '@rasm/automation-tools/tools';
import { Action } from '@rasm/macos-automation/action';
import { Event } from '@rasm/macos-automation/application/event';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { DateTime, Deferred, Duration, Effect, Fiber, Match, Number, PubSub, Ref, Result, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { SyntheticApplication } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, control, entry, installation, instance, open, remembered, target } = SyntheticApplication;
const pasteboard = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'ultramarine' } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const swatches = (children: readonly ReturnType<typeof control>[]) => container(1, 'main', { title: 'Canvas', children: [control(5, 'palette', { text: 'Swatches', kind: 'collection', total: 29, children })] });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('returns the clipboard under the reference its locator takes in the target', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const { run } = yield* open({ client: { pasteboard: () => Effect.succeed(pasteboard), intern: (given) => Ref.update(requests, (held) => [...held, given]).pipe(Effect.as([44])) } });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(Inspect.clipboard());
        assert.deepStrictEqual(value.clipboard, { ...pasteboard, ref: 44 });
        assert.deepStrictEqual(yield* Ref.get(requests), [{ instance: instance.instance, locators: ['clipboard'] }]);
    }),
);

it.effect('refuses a clipboard whose locator takes no reference in the target', () =>
    Effect.gen(function* () {
        const { run } = yield* open({ client: { pasteboard: () => Effect.succeed(pasteboard), intern: () => Effect.succeed([]) } });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(Effect.flip(Inspect.clipboard()));
        assertInstanceOf(value, AutomationToolsError);
        assert.deepStrictEqual([value.reason, value.subject], [{ _tag: 'NotInterned' }, 'clipboard']);
    }),
);

it.effect('continues a collection after the rows actually read, and names no next row past its total', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly (typeof Element.ReadScope.Type)[]>([]);
        const { run } = yield* open({
            read: (scope) =>
                Ref.update(requests, (held) => [...held, scope]).pipe(
                    Effect.as(
                        Match.value(scope).pipe(
                            Match.tag('application', () => ({ sequence: 1, elements: [swatches([])] })),
                            Match.tag('rows', ({ from }) => ({ sequence: from === 20 ? 2 : 3, elements: [swatches([control(6, 'blue', { text: 'Blue', kind: 'row' }), control(7, 'green', { text: 'Green', kind: 'row' })])] })),
                            Match.orElse(() => ({ sequence: 1, elements: [] })),
                        ),
                    ),
                ),
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const middle = yield* run(Inspect.run({ in: 5, from: 20 }));
        assert.deepStrictEqual(middle.value.next, { in: 5, from: 22 });
        assertDefined(middle.value.tree);
        assert.deepStrictEqual(
            middle.value.tree.elements.map(({ ref }) => ref),
            [5],
        );
        const end = yield* run(Inspect.run({ in: 5, from: 27 }));
        assertUndefined(end.value.next);
        assert.deepStrictEqual(
            (yield* Ref.get(requests)).filter((request) => request._tag === 'rows'),
            [
                { _tag: 'rows', ref: 5, from: 20, count: 20 },
                { _tag: 'rows', ref: 5, from: 27, count: 20 },
            ],
        );
    }),
);

it.effect('returns a fresh interface read immediately even if a wait was requested and no event arrives', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: [] })] });
        const { run } = yield* open({ read: (scope) => (scope._tag === 'application' ? Ref.get(reads) : Effect.succeed({ sequence: 0, elements: [] })) });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(reads, { sequence: 2, elements: [container(1, 'main', { title: 'Canvas', children: [control(2, 'fill', { text: 'Fill' })] })] });
        const { value } = yield* run(Inspect.run({ wait: Duration.minutes(1) }));
        assert.strictEqual(value.tree?.sequence, 2);
        assertUndefined(value.event);
    }),
);

it.effect('returns the latest unchanged read without attributing it to a wake once the wait ends', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: [] })] });
        const started = yield* Deferred.make<void>();
        const reread = yield* Deferred.make<void>();
        const armed = yield* Ref.make(false);
        const { run, events } = yield* open({
            read: (scope) =>
                scope._tag === 'application'
                    ? Ref.get(reads).pipe(Effect.tap(({ sequence }) => Deferred.succeed(sequence === 1 ? started : reread, undefined).pipe(Effect.when(Ref.get(armed)))))
                    : Effect.succeed({ sequence: 0, elements: [] }),
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(armed, true);
        const waiting = yield* Effect.forkChild(run(Inspect.run({ wait: Duration.seconds(10) })));
        yield* Deferred.await(started);
        yield* Ref.update(reads, (read) => ({ ...read, sequence: 2 }));
        yield* PubSub.publish(events, Event.InstanceEvent.make({ instance: instance.instance, sequence: 2, at: DateTime.makeUnsafe(2000), change: { _tag: 'hidden', hidden: false } }));
        yield* Deferred.await(reread);
        yield* TestClock.adjust(Duration.millis(9999));
        assertUndefined(waiting.pollUnsafe());
        yield* TestClock.adjust(Duration.millis(1));
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual(value.tree?.sequence, 2);
        assertUndefined(value.event);
    }),
);

it.effect('re-reads an unchanged interface after a matching synthetic instance event arrives', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: [] })] });
        const started = yield* Deferred.make<void>();
        const armed = yield* Ref.make(false);
        const { run, events } = yield* open({
            read: (scope) =>
                scope._tag === 'application'
                    ? Effect.gen(function* () {
                          const read = yield* Ref.get(reads);
                          yield* started.pipe(Deferred.succeed<void>(undefined), Effect.when(Ref.get(armed)));
                          return read;
                      })
                    : Effect.succeed({ sequence: 0, elements: [] }),
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(armed, true);
        const waiting = yield* Effect.forkChild(run(Inspect.run({ wait: Duration.seconds(20) })));
        yield* Deferred.await(started);
        yield* Ref.set(reads, { sequence: 2, elements: [container(1, 'main', { title: 'Canvas', children: [control(2, 'fill', { text: 'Fill' })] })] });
        const changed = Event.InstanceEvent.make({ instance: instance.instance, sequence: 2, at: DateTime.makeUnsafe(2000), change: { _tag: 'focused', control: 2, kind: 'action' } });
        yield* PubSub.publish(events, changed);
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual(value.tree?.sequence, 2);
        assert.deepStrictEqual(value.event, changed.change);
    }),
);

it.effect('inspect with wait right after launch waits past a sequence bump with an identical tree and ignores started events', () =>
    Effect.gen(function* () {
        const canvas = container(1, 'main', { title: 'Canvas', children: [] });
        const reads = yield* Ref.make({ sequence: 0, elements: [canvas] });
        const started = yield* Deferred.make<void>();
        const armed = yield* Ref.make(false);
        const { run, events } = yield* open({
            read: (scope) =>
                scope._tag === 'application'
                    ? Effect.gen(function* () {
                          const read = yield* Ref.get(reads);
                          yield* started.pipe(Deferred.succeed<void>(undefined), Effect.when(Ref.get(armed)));
                          return read;
                      })
                    : Effect.succeed({ sequence: 0, elements: [] }),
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(reads, { sequence: 2, elements: [canvas] });
        yield* Ref.set(armed, true);
        const waiting = yield* Effect.forkChild(run(Inspect.run({ wait: Duration.seconds(20) })));
        yield* Deferred.await(started);
        yield* PubSub.publish(events, Event.InstanceEvent.make({ instance: instance.instance, sequence: 2, at: DateTime.makeUnsafe(1000), change: { _tag: 'started', name: installation.name, url: installation.url } }));
        yield* Ref.set(reads, { sequence: 3, elements: [container(1, 'main', { title: 'Canvas', children: [control(2, 'ready', { text: 'Ready' })] })] });
        const changed = Event.InstanceEvent.make({ instance: instance.instance, sequence: 3, at: DateTime.makeUnsafe(2000), change: { _tag: 'opened', container: 1, kind: 'window', title: 'Canvas', buttons: [], text: [] } });
        yield* PubSub.publish(events, changed);
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual(value.tree?.sequence, 3);
        assert.deepStrictEqual(value.event, changed.change);
    }),
);

it.effect('inspect with wait keeps waiting through unanswered launch reads until a subsequent wake succeeds', () =>
    Effect.gen(function* () {
        const attempts = yield* Ref.make(0);
        const entered = yield* Deferred.make<void>();
        const { run, events } = yield* open({
            read: (scope) =>
                scope._tag === 'application'
                    ? attempts.pipe(
                          Ref.updateAndGet(Number.increment),
                          Effect.tap(() => Deferred.succeed(entered, undefined)),
                          Effect.flatMap((attempt) => (attempt < 3 ? Effect.fail(AutomationError.of({ _tag: 'Unanswered' }, 'interface')) : Effect.succeed({ sequence: 4, elements: [container(1, 'main', { title: 'Canvas', children: [control(2, 'done', { text: 'Done' })] })] }))),
                      )
                    : Effect.succeed({ sequence: 0, elements: [] }),
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const waiting = yield* Effect.forkChild(run(Inspect.run({ wait: Duration.seconds(20) })));
        yield* Deferred.await(entered);
        yield* PubSub.publish(events, Event.InstanceEvent.make({ instance: instance.instance, sequence: 1, at: DateTime.makeUnsafe(1000), change: { _tag: 'hidden', hidden: false } }));
        const ready = Event.InstanceEvent.make({ instance: instance.instance, sequence: 4, at: DateTime.makeUnsafe(2000), change: { _tag: 'opened', container: 1, kind: 'window', title: 'Canvas', buttons: [], text: [] } });
        yield* PubSub.publish(events, ready);
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual(value.tree?.sequence, 4);
        assert.deepStrictEqual(value.event, ready.change);
    }),
);

it.effect('lists as unopened the controls marked to open something that no read has seen open', () =>
    Effect.gen(function* () {
        const main = entry('Canvas', { prefs: remembered('Preferences…', { verified: '1.0' }), plain: remembered('Save', { verified: '1.0' }) }, { verified: '1.0' });
        const { run } = yield* open({
            map: new InterfaceMap({ application: { builds: ['1.0'], options: {}, cursors: {} }, containers: { main } }),
            read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? [container(1, 'main', { title: 'Canvas', children: [control(2, 'prefs', { text: 'Preferences…' }), control(3, 'plain', { text: 'Save' })] })] : [] }),
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(Inspect.run({ unopened: true }));
        assert.deepStrictEqual(
            value.items?.map((item) => item.ref),
            [2],
        );
    }),
);

it.effect('names the other tools seen with the cursor shown, the active tool left out', () =>
    Effect.gen(function* () {
        const pointer = { tool: 'Brush', cursor: { _tag: 'custom', digest: 'brush-digest', hotSpot: [0, 0], size: [16, 16] } } as const;
        const { run } = yield* open({ map: new InterfaceMap({ application: { builds: ['1.0'], options: {}, cursors: { '1.0': { 'brush-digest': { Brush: 4, Pencil: 2, Eraser: 1 } } } }, containers: {} }), read: () => Effect.succeed({ sequence: 1, elements: [], pointer }) });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(Inspect.run({}));
        assert.deepStrictEqual(new Set(value.cursorTools), new Set(['Pencil', 'Eraser']));
    }),
);

it.effect('groups remembered search matches under their container path with interned refs that act drives through openers', () =>
    Effect.gen(function* () {
        const sent = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const main = entry('Canvas', { prefs: remembered('Preferences') });
        const prefs = entry('Preferences', { apply: remembered('Apply') }, { openers: [{ container: 'main', control: 'prefs' }] });
        const { run } = yield* open({
            map: new InterfaceMap({ application: InterfaceMap.empty.application, containers: { main, prefs } }),
            read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? [container(1, 'main', { title: 'Canvas', children: [control(10, 'prefs', { text: 'Preferences' })] })] : [] }),
            client: {
                intern: ({ locators }) => Effect.succeed(locators.map((loc) => (loc === 'apply' ? 88 : 99))),
                act: ({ steps }) => Ref.update(sent, (held) => [...held, steps]).pipe(Effect.as({ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make({ proof: 'accepted' }))), state: instance.state, released: [] })),
            },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const found = yield* run(Inspect.run({ find: 'Apply' }));
        assertUndefined(found.value.items);
        assert.deepStrictEqual(found.value.remembered, { 'Canvas > Preferences': [{ ref: 88, kind: 'action', label: 'Apply' }] });
        const decoded = yield* Schema.decodeUnknownEffect(Tools.act.parametersSchema)({ steps: [{ at: 88 }] });
        yield* run(Act.run(decoded));
        assert.deepStrictEqual(yield* Ref.get(sent), [[{ _tag: 'press', at: 10 }, { _tag: 'press', at: 88 }]]);
    }),
);
