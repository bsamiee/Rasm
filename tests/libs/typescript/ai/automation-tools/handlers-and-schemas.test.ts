import { assert, it } from '@effect/vitest';
import { AutomationToolsError } from '@rasm/automation-tools/errors';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Act } from '@rasm/automation-tools/handlers/act';
import { Applications } from '@rasm/automation-tools/handlers/applications';
import { Diagnostics } from '@rasm/automation-tools/handlers/diagnostics';
import { Inspect } from '@rasm/automation-tools/handlers/inspect';
import { View } from '@rasm/automation-tools/handlers/view';
import { Target } from '@rasm/automation-tools/target';
import { Tools } from '@rasm/automation-tools/tools';
import { Action } from '@rasm/macos-automation/action';
import { Event } from '@rasm/macos-automation/application/event';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { Element } from '@rasm/macos-automation/interface/element';
import { DateTime, Deferred, Duration, Effect, Fiber, Match, Number, Option, PubSub, Ref, Result, Schema, Struct, SubscriptionRef } from 'effect';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, control, fixture, live, row, tree, window } = Fixtures;

const frame = Capture.Frame.make({ png: Uint8Array.of(137, 80, 78, 71), width: 120, height: 80, frame: window.frame, windows: [window.number], backingStore: true });
const source = Capture.fields.source.cases.windows.make({ numbers: [window.number] });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeView = Schema.decodeUnknownEffect(Tools.viewWithObject.parametersSchema);
const decodeAct = Schema.decodeUnknownEffect(Tools.act.parametersSchema);
const sendFrame = View.emitFrames({ instance: live.instance, state: live.state, before: live.state }, source, [frame]);
const target = { row, live };
const swatches = (children: readonly ReturnType<typeof control>[]) => container(1, 'main', { title: 'Canvas', children: [control(5, 'palette', { text: 'Swatches', kind: 'collection', total: 29, children })] });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { given: { duration: 300, annotations: true }, field: 'duration', reason: 'not taken with' },
    { given: { duration: 300, text: true }, field: 'duration', reason: 'not taken with' },
    { given: { duration: 300, of: 'object', id: 'rectangle' }, field: 'duration', reason: 'not taken with' },
    { given: { into: 'file:///synthetic/recording.mov' }, field: 'into', reason: 'takes duration' },
    { given: { of: 'document' }, field: 'id', reason: 'required with' },
    { given: { of: 'object' }, field: 'id', reason: 'required with' },
])('refuses a view with $given for the specific cross-field reason', ({ given, field, reason }) =>
    Effect.gen(function* () {
        const error = yield* Effect.flip(decodeView(given));
        assert.include(error.message, `["${field}"]`);
        assert.include(error.message, reason);
    }),
);

it.effect.each([
    [0, 0, 0, 12],
    [0, 0, 11, 0],
])('rejects each invalid rectangle dimension: %j', (of) =>
    Effect.gen(function* () {
        const error = yield* Effect.flip(decodeView({ of }));
        assert.include(error.message, 'rectangle');
        assert.include(error.message, 'positive size');
    }),
);

it.effect('allows zero rectangle origin, positive dimensions and a timed recording with a file destination', () =>
    Effect.gen(function* () {
        const given = { of: [0, 0, 11, 12] as const, duration: 750, frames: 3, into: 'file:///synthetic/drawing.mov', annotations: false, text: false };
        const value = yield* decodeView(given);
        assert.deepStrictEqual(value, { ...given, duration: Duration.millis(750), into: new URL(given.into) });
    }),
);

it.effect('converts asymmetric image pixels into window coordinates and refuses the exclusive right and bottom edge', () =>
    Effect.gen(function* () {
        const { run } = yield* fixture();
        yield* run(sendFrame);
        const { value } = yield* run(View.point(target, { state: live.state, within: undefined }));
        assert.deepStrictEqual(value([25, 60]), Result.succeed({ at: [150, 320], windows: [7] }));
        const beyond = yield* Effect.forEach(
            [
                [120, 0],
                [0, 80],
                [-1, 10],
            ] as const,
            (pixel) => value(pixel).pipe(Effect.fromResult, Effect.flip),
        );
        assert.deepStrictEqual(
            beyond.map(({ _tag }) => _tag),
            ['InvalidParams', 'InvalidParams', 'InvalidParams'],
        );
        assert.deepStrictEqual(
            beyond.map(({ message }) => message),
            ['point 120,0 outside image of 120 by 80 pixels', 'point 0,80 outside image of 120 by 80 pixels', 'point -1,10 outside image of 120 by 80 pixels'],
        );
    }),
);

it.effect('returns StaleImage if a captured window has moved since the image was shown', () =>
    Effect.gen(function* () {
        const { run } = yield* fixture();
        yield* run(sendFrame);
        const moved = { ...window, frame: [[101, 200], window.frame[1]] } as const;
        const state = Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows: [moved] });
        const { value } = yield* run(View.point(target, { state, within: undefined }));
        const error = yield* value([25, 60]).pipe(Effect.fromResult, Effect.flip);
        assert.deepStrictEqual('reason' in error ? error.reason : undefined, { _tag: 'StaleImage', windows: [7] });
    }),
);

it.effect('retains contact through a nonbatchable key and remaps recording step markers from each delivered batch', () =>
    Effect.gen(function* () {
        const batches = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const { run } = yield* fixture({
            client: {
                act: ({ steps, record }) =>
                    Ref.update(batches, (held) => [...held, steps]).pipe(
                        Effect.as({
                            outcomes: steps.map((_, index) => Result.succeed(Action.StepOutcome.make({ proof: (['delivered', 'posted', 'unchanged', 'accepted'] as const)[index] ?? 'unanswered' }))),
                            state: live.state,
                            released: [],
                            ...(record !== undefined && { frames: Result.succeed([Struct.assign(frame, { markers: [{ _tag: 'step' as const, index: 0, at: DateTime.makeUnsafe(1234) }] })]) }),
                        }),
                    ),
            },
        });
        yield* run(Target.set({ row, instance: live.instance }));
        const given = yield* decodeAct({ steps: [{ key: 'a', edge: 'down' }, { key: 'escape' }, { key: 'a', edge: 'up' }, { key: 'return' }, { key: 'b' }], record: true });
        const { value } = yield* run(Act.run(given));
        const sent = yield* Ref.get(batches);
        assert.deepStrictEqual(
            sent.map((steps) => steps.map((step) => (step._tag === 'key' ? step.key : undefined))),
            [['a', 'escape', 'a', 'return'], ['b']],
        );
        assert.deepStrictEqual(
            value.steps.map(({ index, outcome }) => [index, Result.map(outcome, ({ proof }) => proof)]),
            [
                [0, Result.succeed('delivered' as const)],
                [1, Result.succeed('posted' as const)],
                [2, Result.succeed('unchanged' as const)],
                [3, Result.succeed('accepted' as const)],
                [4, Result.succeed('delivered' as const)],
            ],
        );
        assert.deepStrictEqual(
            value.frames?.pipe(Result.map((frames) => frames.flatMap(({ markers }) => markers))),
            Result.succeed([
                { _tag: 'step' as const, index: 0, at: DateTime.makeUnsafe(1234) },
                { _tag: 'step' as const, index: 4, at: DateTime.makeUnsafe(1234) },
            ]),
        );
    }),
);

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

it.effect('interns a returned synthetic clipboard reference against the target process', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const payload = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'ultramarine' } });
        const { run } = yield* fixture({ client: { pasteboard: () => Effect.succeed(payload), intern: (given) => Ref.update(requests, (held) => [...held, given]).pipe(Effect.as([44])) } });
        yield* run(Target.set({ row, instance: live.instance }));
        const { value } = yield* run(Inspect.clipboard());
        assert.deepStrictEqual(value.clipboard, { types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'ultramarine' }, detectedPatterns: [], ref: 44 });
        assert.strictEqual('locator' in value.clipboard, false);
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

it.effect('parses structured diagnostic lines and preserves invalid JSON or invalid record data verbatim', () =>
    Effect.gen(function* () {
        const structured = '{"timestamp":"2026-01-01T00:02:03Z","severity_text":"INFO","body":"brush created","attributes":{"size":17}}';
        const wrongShape = '{"timestamp":17,"body":"not a diagnostic record"}';
        const raw = 'brush engine initialized';
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const { run } = yield* fixture({
            client: {
                diagnostics: (query) =>
                    Ref.update(requests, (held) => [...held, query]).pipe(
                        Effect.as({
                            reports: [],
                            samples: [],
                            logs: [
                                { file: 'engine.log', text: structured },
                                { file: 'engine.log', text: wrongShape },
                                { file: 'startup.log', text: raw },
                            ],
                            unified: Result.succeed([]),
                            unreadable: [],
                        }),
                    ),
            },
        });
        const { value } = yield* run(Diagnostics.run({ limit: 17, find: 'brush' }));
        assert.deepStrictEqual(value.logs, [
            { file: 'engine.log', entry: { timestamp: DateTime.makeUnsafe('2026-01-01T00:02:03Z'), severity_text: 'INFO', body: 'brush created', attributes: { size: 17 } } },
            { file: 'engine.log', entry: wrongShape },
            { file: 'startup.log', entry: raw },
        ]);
        assert.deepStrictEqual(yield* Ref.get(requests), [{ limit: 17, find: 'brush', folders: [{ url: new URL('file:///synthetic/logs'), glob: '*.log' }] }]);
    }),
);

it.effect.each([
    { count: 2, opaque: false, asked: false },
    { count: 3, opaque: true, asked: false },
    { count: 3, opaque: false, asked: true },
    { count: 2, opaque: true, asked: true },
])('reads visible text only when asked, in sparse and opaque windows alike ($count controls, opaque=$opaque, asked=$asked)', ({ count, opaque, asked }) =>
    Effect.gen(function* () {
        const captures = yield* Ref.make<readonly Capture['mode'][]>([]);
        const controls = Array.from({ length: count }, (_, index) => control(2 + index, `brush-${index}`, { text: `Brush ${index}` }));
        const { run } = yield* fixture({
            read: (scope) => Effect.succeed(tree(11, scope._tag === 'application' ? [container(1, 'main', { title: 'Canvas', children: controls, opaque, window: 7 })] : [])),
            client: { capture: ({ mode }) => Ref.update(captures, (held) => [...held, mode]).pipe(Effect.as({ frames: [Result.succeed(frame)] })) },
        });
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read(target));
        const { value } = yield* run(View.run({ frames: 6, ...(asked && { text: true }) }));
        assert.deepStrictEqual(yield* Ref.get(captures), [{ _tag: 'still', annotations: [], text: asked }]);
        assert.deepStrictEqual(
            value.captures.map(({ instance, frames }) => [instance, frames.map(Result.map(({ width, height }) => [width, height]))]),
            [[live.instance, [Result.succeed([120, 80])]]],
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

it.effect('strips internal locator and positional fields across inspect, view, applications, and act pasteboard outputs', () =>
    Effect.gen(function* () {
        const pasteboard = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'cobalt' } });
        const main = container(1, '["AXWindow","Canvas"]', { title: 'Canvas', window: window.number, children: [control(2, '["AXWindow","Canvas","AXButton"]', { text: 'Fill', positional: true, frame: window.frame })] });
        const { run } = yield* fixture({
            read: (scope) => Effect.succeed(scope._tag === 'menus' ? tree(0, []) : tree(1, [main])),
            client: { capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }), act: () => Effect.succeed({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'accepted' }))], state: live.state, pasteboard: Result.succeed(pasteboard), released: [] }) },
        });
        const opened = yield* run(Applications.run({ action: 'open', application: live.instance }));
        assert.strictEqual('launched' in opened.value, false);
        const inspected = yield* run(Inspect.run({}));
        const searched = yield* run(Inspect.run({ find: 'Fill' }));
        const viewed = yield* run(View.run({ of: 2, frames: 6 }));
        assert.strictEqual('elements' in viewed.value, false);
        const acted = yield* run(Act.run(yield* decodeAct({ steps: [{ at: 2 }], observe: ['pasteboardText'] })));
        const encoded = yield* Effect.all([
            Schema.encodeEffect(Schema.fromJsonString(Tools.applications.successSchema))(opened.value),
            Schema.encodeEffect(Schema.fromJsonString(Tools.inspect.successSchema))(inspected.value),
            Schema.encodeEffect(Schema.fromJsonString(Tools.inspect.successSchema))(searched.value),
            Schema.encodeEffect(Schema.fromJsonString(Tools.view.successSchema))(viewed.value),
            Schema.encodeEffect(Schema.fromJsonString(Tools.act.successSchema))(acted.value),
        ]);
        assert.deepStrictEqual(
            encoded.map((serialized) => [serialized.includes('"locator"'), serialized.includes('"positional"')]),
            encoded.map(() => [false, false]),
        );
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
                          Effect.flatMap((attempt) => (attempt < 3 ? Effect.fail(AutomationError.of({ _tag: 'Reported', code: 'unanswered' }, 'interface')) : Effect.succeed(tree(4, [container(1, 'main', { title: 'Canvas', children: [control(2, 'done', { text: 'Done' })] })])))),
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

it.effect('forwards unseen numeric refs directly to act and omits false replacedOnDisk on open', () =>
    Effect.gen(function* () {
        const sent = yield* Ref.make<readonly unknown[]>([]);
        const { run } = yield* fixture({
            read: () => Effect.succeed(tree(1, [container(1, 'main', { title: 'Notes', children: [] })])),
            launch: () => Effect.succeed({ _tag: 'launched' as const, instance: live.instance, identifier: live.identifier, created: true, replacedOnDisk: false, state: Option.some(live.state), opened: Option.none(), failed: [] }),
            client: { act: ({ steps }) => Ref.update(sent, (held) => [...held, steps]).pipe(Effect.as({ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make({ proof: 'value' }))), state: live.state, released: [] })) },
        });
        const opened = yield* run(Applications.run({ action: 'open', application: row.name }));
        const encoded = yield* Schema.encodeEffect(Schema.fromJsonString(Tools.applications.successSchema))(opened.value);
        assert.strictEqual(encoded.includes('replacedOnDisk'), false);
        const acted = yield* run(Act.run(yield* decodeAct({ steps: [{ at: 59, to: 'Hello' }] })));
        assert.strictEqual(acted.value.steps.length, 1);
        assert.deepStrictEqual(yield* Ref.get(sent), [[{ _tag: 'press', at: 59, to: 'Hello' }]]);
    }),
);

it.effect('scopes inspect in a known container and post-act refreshes without re-reading the full application', () =>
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
            client: { act: () => Effect.succeed({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'value' }))], state: live.state, released: [] }) },
        });
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(scopes, []);
        yield* run(Inspect.run({ in: 2 }));
        assert.deepStrictEqual(yield* Ref.get(scopes), [{ _tag: 'container', ref: 2 }]);
        yield* Ref.set(scopes, []);
        yield* run(Act.run(yield* decodeAct({ steps: [{ at: 3, to: 'Hello' }] })));
        assert.deepStrictEqual(yield* Ref.get(scopes), [{ _tag: 'container', ref: 2 }]);
    }),
);

it.effect('views a window number or cached container without triggering a full interface read', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make(0);
        const main = container(1, 'main', { title: 'Canvas', window: window.number, children: [] });
        const { run } = yield* fixture({ read: (scope) => Ref.update(reads, Number.increment).pipe(Effect.as(tree(1, scope._tag === 'application' ? [main] : []))), client: { capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }) } });
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(View.run({ of: window.number, frames: 6 }));
        assert.strictEqual(yield* Ref.get(reads), 0);
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(reads, 0);
        yield* run(View.run({ of: 1, frames: 6 }));
        assert.strictEqual(yield* Ref.get(reads), 0);
    }),
);
