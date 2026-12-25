import { assert, describe, it, vi } from '@effect/vitest';
import { assertDefined, assertInstanceOf } from '@effect/vitest/utils';
import type { Action } from '@rasm/macos-automation/action';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceRpcs } from '@rasm/macos-automation/interface/rpcs';
import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Effect, Formatter, Option, Order, Ref, Result, Stream, Struct } from 'effect';
import { RpcTest } from 'effect/rpc';
import { TestConsole } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const stated = (failure: unknown) => {
    assertInstanceOf(failure, SearchError);
    return Struct.pick(failure, ['subject', 'reason', 'query', 'candidates']);
};

// --- [FIXTURES] ------------------------------------------------------------------------

const TOOLBAR = [['toolbar', 'tool']] as const;
const CHOICE = Array.append(TOOLBAR, ['choice', 'tool'] as const);
const SELECT = Array.append(TOOLBAR, ['tool', 'select'] as const);
const PEN = Array.append(TOOLBAR, ['tool', 'pen'] as const);
const HAND = Array.append(TOOLBAR, ['tool', 'hand'] as const);
const CANVAS = Array.append(TOOLBAR, ['region', 'canvas'] as const);
const PANEL = [['panel', 'options']] as const;
const MENU = [['menu', 'document']] as const;
const FILE = Array.append(MENU, ['action', 'new'] as const);
const HOLDING = ['rectangle-2'];
const TOOLS = [
    { id: 'select', label: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Select a shape' },
    { id: 'pen', label: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' },
    { id: 'hand', label: 'Hand', shortcut: { key: 'h', modifiers: [] }, help: 'Pan the view' },
] as const;
const toolbarSource = Effect.fnUntraced(function* (script: readonly (typeof TOOLS)[number][] = []) {
    const held = yield* Ref.make<(typeof TOOLS)[number]>(TOOLS[0]);
    return {
        held,
        source: InterfaceSource.toolbar({
            current: Ref.get(held),
            listed: Effect.succeed(TOOLS),
            select: (id) =>
                Array.findFirst(TOOLS, (tool) => tool.id === id && id !== 'hand').pipe(
                    Option.map((tool) => Ref.set(held, tool)),
                    Effect.transposeOption,
                ),
            changes: Stream.mapEffect(Stream.fromIterable(script), (tool) => Ref.set(held, tool)),
            pointer: Effect.succeed({ holding: HOLDING }),
        }),
    };
});

const recordingSource = (root: typeof InterfaceDescription.LocatorPath.Type, kind: InterfaceDescription['containers'][number]['kind'], operated: Ref.Ref<readonly (typeof InterfaceDescription.Operation.Type)[]>) =>
    new InterfaceSource({
        roots: Effect.succeed([root]),
        describe: ({ within }: { readonly within?: typeof InterfaceDescription.LocatorPath.Type }) => Effect.succeed(InterfaceDescription.make({ containers: [{ locator: within ?? root, kind, controls: [] }] })),
        operate: (operation: typeof InterfaceDescription.Operation.Type) => Ref.update(operated, Array.append(operation)),
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('InterfaceSource.toolbar', () => {
    it.effect(
        'describes the active tool as the host reads it, over its listing',
        Effect.fnUntraced(function* () {
            const source = InterfaceSource.toolbar({ current: Effect.succeed({ id: 'pen', label: 'Live Pen', shortcut: { key: 'b', modifiers: ['option'] } }), listed: Effect.succeed(TOOLS), select: () => Effect.void, pointer: Effect.succeed({ holding: HOLDING }) });
            assert.deepStrictEqual(yield* source.roots, [TOOLBAR]);
            assert.deepStrictEqual(yield* source.describe({ within: TOOLBAR }), {
                containers: [
                    {
                        locator: TOOLBAR,
                        kind: 'toolbar',
                        controls: [
                            {
                                locator: CHOICE,
                                label: { text: 'tool' },
                                kind: 'choice',
                                selected: 'attribute',
                                value: { _tag: 'text', value: 'Live Pen' },
                                options: [
                                    { locator: SELECT, label: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Select a shape' },
                                    { locator: PEN, label: 'Live Pen', shortcut: { key: 'b', modifiers: ['option'] }, help: 'Draw a path' },
                                    { locator: HAND, label: 'Hand', shortcut: { key: 'h', modifiers: [] }, help: 'Pan the view' },
                                ],
                            },
                        ],
                    },
                ],
                pointer: { tool: 'Live Pen', shortcut: { key: 'b', modifiers: ['option'] }, holding: HOLDING },
            });
        }),
    );

    it.effect(
        'refuses a description within another root',
        Effect.fnUntraced(function* () {
            const { source } = yield* toolbarSource();
            assert.deepStrictEqual(stated(yield* Effect.flip(source.describe({ within: PANEL }))), { subject: 'toolbar container', reason: { _tag: 'Missing' }, query: Formatter.format(PANEL), candidates: [Formatter.format(TOOLBAR)] });
        }),
    );

    it.effect.each([
        { name: 'its option', press: { _tag: 'press', locator: PEN } },
        { name: 'its label in the choice', press: { _tag: 'press', locator: CHOICE, to: 'Pen' } },
    ] as const)(
        'selects a listed tool by $name',
        Effect.fnUntraced(function* ({ press }) {
            const { held, source } = yield* toolbarSource();
            yield* source.operate(press);
            assert.strictEqual((yield* Ref.get(held)).id, 'pen');
        }),
    );

    it.effect(
        'refuses a selection the host reads back as another tool',
        Effect.fnUntraced(function* () {
            const { source } = yield* toolbarSource();
            assert.deepStrictEqual(stated(yield* Effect.flip(source.operate({ _tag: 'press', locator: HAND }))), { subject: 'active tool', reason: { _tag: 'Missing' }, query: 'hand', candidates: ['select', 'Selection'] });
        }),
    );

    it.effect.each([
        { name: 'a number as the tool of a choice', press: { _tag: 'press', locator: CHOICE, to: 5 }, tag: 'IllegalArgumentError' },
        { name: 'a value for a tool', press: { _tag: 'press', locator: PEN, to: 'Pen' }, tag: 'IllegalArgumentError' },
        { name: 'a press outside its toolbar', press: { _tag: 'press', locator: PANEL }, tag: 'SearchError' },
    ] as const)(
        'refuses $name',
        Effect.fnUntraced(function* ({ press, tag }) {
            const { held, source } = yield* toolbarSource();
            assert.strictEqual((yield* Effect.flip(source.operate(press)))._tag, tag);
            assert.strictEqual((yield* Ref.get(held)).id, 'select');
        }),
    );

    it.effect(
        'states and selects a tool by its id when the host lists none',
        Effect.fnUntraced(function* () {
            const held = yield* Ref.make('pen');
            const source = InterfaceSource.toolbar({
                current: held.pipe(
                    Ref.get,
                    Effect.map((id) => ({ id, label: 'Displayed tool' })),
                ),
                select: (id) => Ref.set(held, id),
            });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls, [{ locator: CHOICE, label: { text: 'tool' }, kind: 'choice', selected: 'attribute', value: { _tag: 'text', value: 'pen' } }]);
            yield* source.operate({ _tag: 'press', locator: CHOICE, to: 'select' });
            assert.strictEqual(yield* Ref.get(held), 'select');
        }),
    );

    it.effect(
        'describes the options of the active tool under its locator',
        Effect.fnUntraced(function* () {
            const source = InterfaceSource.toolbar({
                current: Effect.succeed(TOOLS[1]),
                select: () => Effect.die('unexpected selection'),
                options: { describe: (at) => Effect.succeed([{ locator: Array.append(at, ['number', 'thickness'] as const), kind: 'number', value: { _tag: 'integer', value: 3 } }]), operate: () => Effect.die('unexpected operation') },
            });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls[1], { locator: [...PEN, ['number', 'thickness']], kind: 'number', value: { _tag: 'integer', value: 3 } });
        }),
    );

    it.effect.each([
        { name: 'sets an option of the active tool by its path below the tool', tool: TOOLS[1], outcome: 'set', calls: [['pen', ['stroke', 'thickness'], 27]] },
        { name: 'refuses an option of an inactive tool', tool: TOOLS[0], outcome: { subject: 'current tool option', reason: { _tag: 'Missing' }, query: 'pen', candidates: ['select'] }, calls: [] },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ tool, outcome, calls }) {
            const operate = vi.fn<(id: string, path: readonly string[], to: unknown) => Effect.Effect<void>>(() => Effect.void);
            const source = InterfaceSource.toolbar({ current: Effect.succeed(tool), select: () => Effect.die('unexpected selection'), options: { describe: () => Effect.succeed([]), operate } });
            const read = yield* Effect.match(source.operate({ _tag: 'press', locator: [...PEN, ['group', 'stroke'], ['number', 'thickness']], to: 27 }), { onSuccess: () => 'set', onFailure: stated });
            assert.deepStrictEqual<unknown>(read, outcome);
            assert.deepStrictEqual<unknown>(operate.mock.calls, calls);
        }),
    );

    it.effect(
        'draws on the canvas in document coordinates, keeping pressure, tilt, and modifiers',
        Effect.fnUntraced(function* () {
            const frame = [
                [10, 20],
                [100, 60],
            ] as const;
            const apply = vi.fn<(input: typeof Action.PointerInput.Type) => Effect.Effect<{ readonly member: string; readonly approximated: readonly ['pressure'] }>>(() => Effect.succeed({ member: 'draw', approximated: ['pressure'] }));
            const source = InterfaceSource.toolbar({ current: Effect.succeed(TOOLS[0]), select: () => Effect.void, canvas: { view: Effect.succeedSome({ frame, transform: [2, -1, 3, 4, 7, -9] }), apply } });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls[1], { locator: CANVAS, kind: 'region', label: { text: 'canvas' }, frame });
            const route = yield* source.operate({
                _tag: 'pointer',
                locator: CANVAS,
                input: {
                    pointer: [13, 25, 0.25, -0.5, 0.7],
                    path: [
                        [9, 23, 0.75, 0.1, -0.6],
                        [16, 19, 0.9, 0.2, -0.3],
                    ],
                    modifiers: ['shift'],
                },
            });
            assert.deepStrictEqual(route, { _tag: 'source', member: 'draw', approximated: ['pressure'] });
            assert.deepStrictEqual(apply.mock.calls, [
                [
                    {
                        pointer: [28, 8, 0.25, -0.5, 0.7],
                        path: [
                            [14, 4, 0.75, 0.1, -0.6],
                            [16, -19, 0.9, 0.2, -0.3],
                        ],
                        modifiers: ['shift'],
                    },
                ],
            ]);
        }),
    );

    it.effect(
        'describes no canvas without an open document',
        Effect.fnUntraced(function* () {
            const source = InterfaceSource.toolbar({ current: Effect.succeed(TOOLS[0]), select: () => Effect.void, canvas: { view: Effect.succeedNone, apply: () => Effect.die('unexpected drawing') } });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls.map(Struct.get('locator')), [CHOICE]);
        }),
    );

    it.effect.each([
        { name: 'without an open document', locator: CANVAS, tag: 'NoSuchElementError' },
        { name: 'outside the canvas', locator: PANEL, tag: 'SearchError' },
    ] as const)(
        'refuses a pointer $name',
        Effect.fnUntraced(function* ({ locator, tag }) {
            const source = InterfaceSource.toolbar({ current: Effect.succeed(TOOLS[0]), select: () => Effect.void, canvas: { view: Effect.succeedNone, apply: () => Effect.die('unexpected drawing') } });
            assert.strictEqual((yield* Effect.flip(source.operate({ _tag: 'pointer', locator, input: { pointer: [20, 30], modifiers: [] } })))._tag, tag);
        }),
    );

    it.effect(
        'emits the pointer only when a host notice changed it',
        Effect.fnUntraced(function* () {
            const { source } = yield* toolbarSource([TOOLS[0], TOOLS[1], TOOLS[1], TOOLS[0]]);
            assertDefined(source.pointer);
            assert.deepStrictEqual(yield* Stream.runCollect(source.pointer), [
                { holding: HOLDING, tool: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' },
                { holding: HOLDING, tool: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Select a shape' },
            ]);
        }),
    );

    it.effect(
        'logs each run of failed pointer reads once and emits the readings after it',
        Effect.fnUntraced(function* () {
            const unreadable = Result.fail(new Cause.UnknownError('unreadable', 'tool unreadable'));
            const closed = Result.fail(new Cause.UnknownError('document missing', 'document unreadable'));
            const read = yield* Ref.make<Result.Result<(typeof TOOLS)[number], Cause.UnknownError>>(unreadable);
            const { pointer } = InterfaceSource.toolbar({
                current: read.pipe(Ref.get, Effect.flatMap(Effect.fromResult)),
                select: () => Effect.void,
                changes: Stream.mapEffect(Stream.make(closed, Result.succeed(TOOLS[1]), Result.succeed(TOOLS[1]), unreadable, closed, Result.succeed(TOOLS[2])), (next) => Ref.set(read, next)),
            });
            assertDefined(pointer);
            assert.deepStrictEqual(yield* Stream.runCollect(pointer), [
                { tool: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' },
                { tool: 'Hand', shortcut: { key: 'h', modifiers: [] }, help: 'Pan the view' },
            ]);
            assert.strictEqual((yield* TestConsole.logLines).filter((line) => line === 'pointer read failed').length, 2);
        }),
    );
});

describe('InterfaceSource.merge', () => {
    it.effect(
        'operates and describes a locator through the source holding its root',
        Effect.fnUntraced(function* () {
            const [panelCalls, menuCalls] = yield* Effect.all([Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([]), Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([])]);
            const merged = recordingSource(PANEL, 'panel', panelCalls).merge(recordingSource(MENU, 'menuBar', menuCalls));
            yield* merged.operate({ _tag: 'press', locator: FILE });
            yield* merged.operate({ _tag: 'press', locator: PANEL, to: true });
            assert.deepStrictEqual(yield* Ref.get(menuCalls), [{ _tag: 'press', locator: FILE }]);
            assert.deepStrictEqual(yield* Ref.get(panelCalls), [{ _tag: 'press', locator: PANEL, to: true }]);
            assert.deepStrictEqual(yield* merged.describe({ within: FILE }), { containers: [{ locator: FILE, kind: 'menuBar', controls: [] }] });
        }),
    );

    it.effect(
        'refuses a root no source holds, naming those they hold',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([]);
            const merged = recordingSource(PANEL, 'panel', calls).merge(recordingSource(MENU, 'menuBar', calls));
            assert.deepStrictEqual(yield* merged.roots, [PANEL, MENU]);
            assert.deepStrictEqual(stated(yield* Effect.flip(merged.operate({ _tag: 'press', locator: CHOICE }))), { subject: 'interface source root', reason: { _tag: 'Missing' }, query: Formatter.format(TOOLBAR), candidates: [Formatter.format(PANEL), Formatter.format(MENU)] });
            assert.deepStrictEqual(yield* Ref.get(calls), []);
        }),
    );

    it.effect(
        'lists containers in source order under the tool the last source states',
        Effect.fnUntraced(function* () {
            const source = (described: InterfaceDescription) => new InterfaceSource({ roots: Effect.succeed(described.containers.map(Struct.get('locator'))), describe: () => Effect.succeed(described), operate: () => Effect.void });
            const panel = InterfaceDescription.make({ containers: [{ locator: PANEL, kind: 'panel', controls: [] }], pointer: { tool: 'Pen', help: 'Draw', holding: HOLDING } });
            const menu = InterfaceDescription.make({ containers: [{ locator: MENU, kind: 'menuBar', controls: [] }], pointer: { tool: 'Hand' } });
            assert.deepStrictEqual(yield* source(panel).merge(source(menu)).describe({}), { containers: [...panel.containers, ...menu.containers], pointer: { tool: 'Hand', holding: HOLDING } });
        }),
    );

    it.effect.each([
        { failing: ['panel', 'menu'], expected: ['menu', 'panel'] },
        { failing: ['menu'], expected: ['menu'] },
    ] as const)(
        'reports every source that failed to describe: $expected',
        Effect.fnUntraced(function* ({ failing, expected }) {
            const source = (name: 'panel' | 'menu', root: typeof InterfaceDescription.LocatorPath.Type) =>
                new InterfaceSource({ roots: Effect.succeed([root]), describe: () => (Array.contains(failing, name) ? Effect.fail(new Cause.UnknownError(name, name)) : Effect.succeed(InterfaceDescription.make({ containers: [] }))), operate: () => Effect.void });
            const cause = yield* source('panel', PANEL).merge(source('menu', MENU)).describe({}).pipe(Effect.sandbox, Effect.flip);
            assert.deepStrictEqual<readonly string[]>(
                Array.sort(
                    cause.reasons.filter(Cause.isFailReason).map(({ error }) => error.message),
                    Order.String,
                ),
                expected,
            );
        }),
    );

    it.effect(
        'keeps the pointer of one source when that of another fails',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make<readonly (typeof InterfaceDescription.Operation.Type)[]>([]);
            const left = new InterfaceSource({ ...recordingSource(PANEL, 'panel', calls), pointer: Stream.fail('panel unreadable') });
            const right = new InterfaceSource({ ...recordingSource(MENU, 'menuBar', calls), pointer: Stream.make({ tool: 'Pen' }, { tool: 'Hand' }) });
            const { pointer = Stream.empty } = left.merge(right);
            assert.deepStrictEqual(yield* Stream.runCollect(pointer), [{ tool: 'Pen' }, { tool: 'Hand' }]);
        }),
    );
});

describe('InterfaceSource.protocol', () => {
    const { handlers, events } = new InterfaceSource({
        roots: Effect.succeed([]),
        describe: () => Effect.fail(new Cause.TimeoutError('server offline')),
        operate: () => Effect.succeed({ _tag: 'source', member: 'draw', approximated: [] }),
        pointer: Stream.make({ tool: 'Pen', shortcut: { key: 'p', modifiers: [] } }),
    }).protocol();

    it.effect(
        'reports a source failure while the same client can operate a locator',
        Effect.fnUntraced(function* () {
            const client = yield* RpcTest.makeClient(InterfaceRpcs).pipe(Effect.provide(handlers));
            const failure = yield* Effect.flip(client.describe({}));
            assertInstanceOf(failure, AutomationError);
            assert.strictEqual(failure.message, 'server offline');
            assert.deepStrictEqual(yield* client.operate({ _tag: 'press', locator: PEN }), { _tag: 'source', member: 'draw', approximated: [] });
        }),
    );

    it.effect(
        'pushes the pointer encoded, without its empty modifiers',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* Stream.runCollect(events), [{ name: 'pointer', target: Option.none(), detail: Option.some({ tool: 'Pen', shortcut: { key: 'p' } }) }]);
        }),
    );
});
