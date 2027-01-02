import { assert, it } from '@effect/vitest';
import { assertUndefined } from '@effect/vitest/utils';
import { Action } from '@rasm/macos-automation/action';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import type { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import type { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { Array, DateTime, Deferred, Duration, Effect, Fiber, Match, Number, Ref, Result, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { FakeApplication } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeTree = Schema.decodeUnknownEffect(Schema.Struct({ tree: Schema.Struct({ sequence: Schema.Int, elements: Schema.Array(Schema.Struct({ ref: Schema.Int })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, entry, frame, installation, instance, open, storedControl, window, withSupervisor } = FakeApplication;
const opening = { action: 'open', application: instance.instance } as const;

const canvas = (...children: readonly InterfaceElement[]) => [container(1, 'main', { title: 'Canvas', children })];
const swatches = (children: readonly ReturnType<typeof control>[]) => container(1, 'main', { title: 'Canvas', children: [control(5, 'palette', { text: 'Swatches', kind: 'collection', total: 29, children })] });

const watched = Effect.fnUntraced(function* (first: InterfaceTree) {
    const [reads, readStarted, reread, armed] = yield* Effect.all([Ref.make(first), Deferred.make<void>(), Deferred.make<void>(), Ref.make(false)]);
    const application = yield* open({ read: (scope) => (scope._tag === 'application' ? Ref.get(reads).pipe(Effect.tap(({ sequence }) => Deferred.succeed(sequence === first.sequence ? readStarted : reread, undefined).pipe(Effect.when(Ref.get(armed))))) : Effect.succeed({ sequence: 0, elements: [] })) });
    yield* application.call('applications', opening);
    return {
        reads,
        reread: Deferred.await(reread),
        happen: (sequence: number, change: InstanceEvent['change'], referenceScope?: string) => application.publish(InstanceEvent.make({ instance: instance.instance, sequence, at: DateTime.makeUnsafe(sequence * 1000), change }), referenceScope),
        wait: Effect.fnUntraced(function* (wait: number) {
            yield* Ref.set(armed, true);
            const waiting = yield* Effect.forkChild(application.call('inspect', { wait }));
            yield* Effect.raceFirst(Deferred.await(readStarted), Deferred.await(reread));
            return waiting;
        }),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [READS]

it.effect('transforms only screen points and preserves native inspection capabilities and results', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly InterfaceQuery[]>([]);
        const reference = { session: '550e8400-e29b-41d4-a716-446655440000', slot: 0 };
        const xml = '<?xml version="1.0" encoding="UTF-8"?><hierarchy root="0" visited="1"/>';
        const node = { reference, depth: 0, source: 'element', attributes: [], edges: [], limits: [] } as const;
        const writability = { AXValue: Result.succeed(false) };
        const unresolved = { _tag: 'unresolved' } as const;
        const rows = { name: 'AXRows', observation: { _tag: 'value', value: { _tag: 'list', values: [{ _tag: 'element', id: reference }, unresolved, { _tag: 'list', values: [unresolved, unresolved] }] } }, offset: 9, truncated: true } as const;
        const children = { name: 'AXChildren', observation: { _tag: 'value', value: { _tag: 'list', values: [{ _tag: 'element', id: reference }, unresolved, unresolved] } }, offset: 2, nextOffset: 5 } as const;
        const hidden = { name: 'AXValue', observation: { _tag: 'protected' } } as const;
        const failure = AutomationError.of({ _tag: 'notOpen' }, 'row');
        const refused = { _tag: 'AutomationError', reason: 'notOpen', values: [], message: 'row not open' };
        const attributes = [{ ...rows, referenceErrors: { 3: failure } }, hidden];
        const encoded = [{ ...rows, referenceErrors: { 3: refused } }, hidden];
        const nodes = [{ ...node, attributes, edges: [{ ...children, referenceErrors: { 1: failure } }], attributeNames: Result.succeed(['AXValue']), writability }];
        const matches = [{ reference, attributes, writability, actions: Result.succeed([{ identifier: 'AXPress' }]) }];
        const graph = { root: reference, unbound: 0, nodes, xml };
        const answer = { matches: [], visited: 1, limits: [] };
        const range = { _tag: 'value', value: { _tag: 'range', location: 5, length: 2 } } as const;
        const line = { _tag: 'value', value: { _tag: 'integer', value: '3' } } as const;
        const layout = { _tag: 'value', value: { _tag: 'point', value: [4, 7] } } as const;
        const response = (query: InterfaceQuery) =>
            Match.value(query).pipe(
                Match.when({ inspection: { xml: 'metadata' } }, () => ({ inspection: graph })),
                Match.when({ inspection: Match.defined }, () => ({ inspection: { root: reference, unbound: 0, nodes: [] } })),
                Match.when({ parameterized: { _tag: 'lineForIndex' } }, () => ({ parameterized: { reference, observation: line } })),
                Match.when({ parameterized: { _tag: 'layoutPointForScreenPoint' } }, () => ({ parameterized: { reference, observation: layout } })),
                Match.when({ parameterized: Match.defined }, () => ({ parameterized: { reference, observation: range } })),
                Match.orElse(() => ({ matches })),
            );
        const { call } = yield* open({ client: { capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }), query: ({ query }) => Ref.update(requests, Array.append(query)).pipe(Effect.as({ ...answer, ...response(query) })) } });
        yield* call('applications', opening);
        yield* call('view');
        const point = { at: [150, 245], in: window.number, space: 'screen' } as const;
        const inspection = { attributes: [], details: ['attributeNames'], checkingSettable: ['AXValue'], relationships: ['AXChildren'], maxDepth: 2, arrayOffsets: { AXChildren: 2 }, xml: 'metadata' } as const;
        const omitted = yield* call('inspect', point);
        const { value, content } = yield* call('inspect', { ...point, inspection });
        const query = { matching: { identifier: 'snapToGrid', subrole: 'AXToggle', attributes: { AXEnabled: true } }, attributes: [], details: ['actions'], checkingSettable: ['AXValue'] } as const;
        const selection = yield* call('inspect', { query });
        assert.deepStrictEqual(selection.value['query'], { ...answer, matches: [{ reference, attributes: encoded, writability: { AXValue: false }, actions: [{ identifier: 'AXPress' }] }] });
        const text = yield* call('inspect', { in: { _tag: 'window', id: window.number }, at: [25, 22.5], parameterized: { _tag: 'rangeForPosition', at: [11.5, 62] } });
        const bound = yield* call('inspect', { in: reference, space: 'screen', parameterized: { _tag: 'rangeForPosition', at: [-23.5, 70] } });
        const converted = yield* call('inspect', { in: reference, parameterized: { _tag: 'layoutPointForScreenPoint', at: [11.5, 62] } });
        const offsets = [
            { _tag: 'lineForIndex', index: 6 },
            { _tag: 'rangeForLine', line: 3 },
            { _tag: 'rangeForIndex', index: 6 },
            { _tag: 'styleRangeForIndex', index: 6 },
            { _tag: 'attribute', name: 'AXIndexForChildUIElement', parameter: { _tag: 'list', values: [{ _tag: 'element', ref: reference }] } },
        ] as const;
        const reads = yield* Effect.forEach(offsets, (parameterized) => call('inspect', { in: reference, parameterized }));
        const root: InterfaceQuery['root'] = { _tag: 'point', at: point.at, window: window.number };
        const element: InterfaceQuery['root'] = { _tag: 'element', ref: reference };
        assert.deepStrictEqual(yield* Ref.get(requests), [
            { root, inspection: {} },
            { root, inspection },
            { root: { _tag: 'application' }, ...query },
            { root, parameterized: { _tag: 'rangeForPosition', at: [123, 324] } },
            { root: element, parameterized: { _tag: 'rangeForPosition', at: [-23.5, 70] } },
            { root: element, parameterized: { _tag: 'layoutPointForScreenPoint', at: [123, 324] } },
            ...offsets.map((parameterized) => ({ root: element, parameterized })),
        ]);
        const expected = { reference, observation: range, visited: 1, limits: [] };
        assert.deepStrictEqual(text.value['parameterized'], { ...expected, window: window.number, at: point.at });
        assert.deepStrictEqual(bound.value['parameterized'], expected);
        assert.deepStrictEqual(converted.value['parameterized'], { ...expected, observation: layout });
        assert.deepStrictEqual(
            reads.map((read) => read.value['parameterized']),
            [{ ...expected, observation: line }, expected, expected, expected, expected],
        );
        const projected = { root: reference, unbound: 0, nodes: [], visited: 1, limits: [], window: window.number, at: point.at };
        assert.deepStrictEqual(omitted.value['inspection'], projected);
        assert.deepStrictEqual(value['inspection'], { ...projected, nodes: [{ ...node, attributes: encoded, edges: [{ ...children, referenceErrors: { 1: refused } }], attributeNames: ['AXValue'], writability: { AXValue: false } }] });
        assert.deepStrictEqual(
            content.filter(({ type }) => type === 'resource'),
            [{ type: 'resource', resource: { uri: `urn:uuid:${reference.session}#${reference.slot}`, mimeType: 'application/xml', text: xml } }],
        );
    }),
);

it.effect('continues a collection after the rows actually read, and names no next row past its total', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly (typeof InterfaceTree.Scope.Type)[]>([]);
        const { call } = yield* open({
            read: (scope) =>
                Ref.update(requests, Array.append(scope)).pipe(
                    Effect.as(
                        Match.value(scope).pipe(
                            Match.tag('application', () => ({ sequence: 1, elements: [swatches([])] })),
                            Match.tag('rows', ({ from }) => ({ sequence: from === 20 ? 2 : 3, elements: [swatches([control(6, 'blue', { text: 'Blue', kind: 'row' }), control(7, 'green', { text: 'Green', kind: 'row' })])] })),
                            Match.orElse(() => ({ sequence: 1, elements: [] })),
                        ),
                    ),
                ),
        });
        yield* call('applications', opening);
        const middle = yield* call('inspect', { in: 5, from: 20 });
        assert.deepStrictEqual(middle.value['next'], { in: 5, from: 22 });
        const { tree } = yield* decodeTree(middle.value);
        assert.deepStrictEqual(
            tree.elements.map(({ ref }) => ref),
            [5],
        );
        const end = yield* call('inspect', { in: 5, from: 27 });
        assertUndefined(end.value['next']);
        assert.deepStrictEqual(
            (yield* Ref.get(requests)).filter((request) => request._tag === 'rows'),
            [
                { _tag: 'rows', ref: 5, from: 20, count: 20 },
                { _tag: 'rows', ref: 5, from: 27, count: 20 },
            ],
        );
    }),
);

// --- [WAITS]

it.effect('returns a read that already differs at once, whatever the wait asked for', () =>
    Effect.gen(function* () {
        const { reads, wait } = yield* watched({ sequence: 1, elements: canvas() });
        yield* Ref.set(reads, { sequence: 2, elements: canvas(control(2, 'fill', { text: 'Fill' })) });
        const { value } = yield* Effect.flatMap(wait(60_000), Fiber.join);
        assert.strictEqual((yield* decodeTree(value)).tree.sequence, 2);
        assertUndefined(value['event']);
    }),
);

it.effect('returns the latest unchanged read without attributing it to a wake once the wait ends', () =>
    Effect.gen(function* () {
        const { reads, wait, happen, reread } = yield* watched({ sequence: 1, elements: canvas() });
        const waiting = yield* wait(10_000);
        yield* Ref.set(reads, { sequence: 2, elements: canvas() });
        yield* happen(2, { _tag: 'hidden', hidden: false });
        yield* reread;
        yield* TestClock.adjust(Duration.millis(9999));
        assertUndefined(waiting.pollUnsafe());
        yield* TestClock.adjust(Duration.millis(1));
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual((yield* decodeTree(value)).tree.sequence, 2);
        assertUndefined(value['event']);
    }),
);

it.effect('ignores a retired watch’s close and names the current event that changed the interface', () =>
    withSupervisor(function* (settle) {
        const { reads, wait, happen } = yield* watched({ sequence: 1, elements: canvas() });
        const waiting = yield* wait(20_000);
        yield* Ref.set(reads, { sequence: 2, elements: canvas(control(2, 'fill', { text: 'Fill' })) });
        yield* happen(90, { _tag: 'closed', container: 1, kind: 'window' }, '00000000-0000-4000-8000-000000000043');
        yield* settle;
        assertUndefined(waiting.pollUnsafe());
        const focused = { _tag: 'focused', control: 2, kind: 'action' } as const;
        yield* happen(2, focused);
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual((yield* decodeTree(value)).tree.sequence, 2);
        assert.deepStrictEqual(value['event'], focused);
    }),
);

it.effect('waits past a sequence that moved over an identical tree, and past the start of the application', () =>
    withSupervisor(function* (settle) {
        const { reads, wait, happen } = yield* watched({ sequence: 0, elements: canvas() });
        yield* Ref.set(reads, { sequence: 2, elements: canvas() });
        const waiting = yield* wait(20_000);
        yield* settle;
        assertUndefined(waiting.pollUnsafe());
        yield* Ref.set(reads, { sequence: 4, elements: canvas(control(2, 'ready', { text: 'Ready' })) });
        yield* happen(3, { _tag: 'started', name: installation.name, url: installation.url });
        yield* settle;
        assertUndefined(waiting.pollUnsafe());
        yield* happen(4, { _tag: 'opened', container: 1, kind: 'window', title: 'Canvas', buttons: [], text: [] });
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual((yield* decodeTree(value)).tree.sequence, 4);
        assert.deepStrictEqual(value['event'], { _tag: 'opened', container: 1, kind: 'window', title: 'Canvas', buttons: [] });
    }),
);

it.effect.each(['unanswered', 'unresponsive', 'circuitOpen'] as const)('coalesces events during a read refused as %s and retries once for the newest event', (reason) =>
    withSupervisor(function* (settle) {
        const [attempts, entered, release] = yield* Effect.all([Ref.make(0), Deferred.make<void>(), Deferred.make<void>()]);
        const read = Effect.gen(function* () {
            const attempt = yield* Ref.updateAndGet(attempts, Number.increment);
            yield* attempt === 3 ? Effect.andThen(Deferred.succeed(entered, undefined), Deferred.await(release)) : Effect.void;
            return yield* Match.value(attempt).pipe(
                Match.when(1, () => Effect.succeed({ sequence: 1, elements: canvas() })),
                Match.whenOr(2, 3, () => AutomationError.of({ _tag: reason }, 'interface')),
                Match.orElse(() => Effect.succeed({ sequence: 5, elements: canvas(control(2, 'done', { text: 'Done' })) })),
            );
        });
        const { call, publish } = yield* open({ read: (scope) => (scope._tag === 'application' ? read : Effect.succeed({ sequence: 0, elements: [] })) });
        const happen = (sequence: number, change: InstanceEvent['change']) => publish(InstanceEvent.make({ instance: instance.instance, sequence, at: DateTime.makeUnsafe(sequence * 1000), change }));
        const focused = { _tag: 'focused', control: 2, kind: 'action' } as const;
        yield* call('applications', opening);
        const waiting = yield* Effect.forkChild(call('inspect', { wait: 20_000 }));
        yield* settle;
        yield* happen(2, { _tag: 'hidden', hidden: false });
        yield* Deferred.await(entered);
        yield* happen(3, { _tag: 'hidden', hidden: true });
        yield* happen(5, focused);
        yield* happen(4, { _tag: 'hidden', hidden: false });
        yield* settle;
        yield* Deferred.succeed(release, undefined);
        const { value } = yield* Fiber.join(waiting);
        assert.strictEqual((yield* decodeTree(value)).tree.sequence, 5);
        assert.deepStrictEqual(value['event'], focused);
        assert.strictEqual(yield* Ref.get(attempts), 4);
    }),
);

// --- [INTERFACE_MAP]

it.effect('lists as unopened the controls marked to open something that no read has seen open', () =>
    Effect.gen(function* () {
        const main = entry('Canvas', { prefs: storedControl('Preferences…', { lastBuild: '1.0' }), plain: storedControl('Save', { lastBuild: '1.0' }) }, { lastBuild: '1.0' });
        const { call } = yield* open({
            map: new InterfaceMap({ application: { builds: ['1.0'], options: {}, cursors: {} }, containers: { main } }),
            read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? canvas(control(2, 'prefs', { text: 'Preferences…' }), control(3, 'plain', { text: 'Save' })) : [] }),
        });
        yield* call('applications', opening);
        const { value } = yield* call('inspect', { unopened: true });
        assert.deepStrictEqual(value['items'], [{ ref: 2, kind: 'action', label: 'Preferences…' }]);
    }),
);

it.effect('names the other tools seen with the cursor shown, the active tool left out', () =>
    Effect.gen(function* () {
        const pointer = { tool: 'Brush', cursor: { _tag: 'custom', digest: 'brush-digest', hotSpot: [0, 0], size: [16, 16] } } as const;
        const { call } = yield* open({ map: new InterfaceMap({ application: { builds: ['1.0'], options: {}, cursors: { '1.0': { 'brush-digest': { Brush: 4, Pencil: 2, Eraser: 1 } } } }, containers: {} }), read: () => Effect.succeed({ sequence: 1, elements: [], pointer }) });
        yield* call('applications', opening);
        assert.deepStrictEqual((yield* call('inspect')).value['cursorTools'], ['Pencil', 'Eraser']);
    }),
);

it.effect('refuses a remembered match the server gives no reference, naming its path', () =>
    Effect.gen(function* () {
        const { call } = yield* open({ map: new InterfaceMap({ application: InterfaceMap.empty.application, containers: { closed: entry('Gallery', { past: storedControl('Past') }) } }), client: { intern: () => Effect.succeed([]) } });
        yield* call('applications', opening);
        assert.strictEqual((yield* Effect.flip(call('inspect', { find: 'Past' }))).message, 'Gallery > Past: not interned');
    }),
);

it.effect('groups remembered search matches under their container path with interned refs that act drives through openers', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const main = entry('Canvas', { prefs: storedControl('Preferences') });
        const prefs = entry('Preferences', { apply: storedControl('Apply') }, { openers: [{ container: 'main', control: 'prefs' }] });
        const { call } = yield* open({
            map: new InterfaceMap({ application: InterfaceMap.empty.application, containers: { main, prefs } }),
            read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? canvas(control(10, 'prefs', { text: 'Preferences' })) : [] }),
            client: {
                intern: ({ locators }) => Effect.succeed(locators.map((locator) => (locator === 'apply' ? 88 : 99))),
                act: ({ steps }) => Ref.update(requests, Array.append(steps)).pipe(Effect.as({ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make({ proof: 'accepted' }))), state: instance.state, released: [] })),
            },
        });
        yield* call('applications', opening);
        const search = yield* call('inspect', { find: 'Apply' });
        assertUndefined(search.value['items']);
        assert.deepStrictEqual(search.value['remembered'], { 'Canvas > Preferences': [{ ref: 88, kind: 'action', label: 'Apply' }] });
        yield* call('act', { steps: [{ at: 88 }] });
        assert.deepStrictEqual(yield* Ref.get(requests), [
            [
                { _tag: 'press', at: 10 },
                { _tag: 'press', at: 88 },
            ],
        ]);
    }),
);
