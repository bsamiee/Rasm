import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf } from '@effect/vitest/utils';
import type { Action } from '@rasm/macos-automation/action';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceRpcs } from '@rasm/macos-automation/interface/rpcs';
import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Effect, Formatter, Option, Order, Ref, Result, Stream, Struct } from 'effect';
import { RpcTest } from 'effect/rpc';
import { Spy, TestConsole } from 'effect/testing';

// --- [VALUES] --------------------------------------------------------------------------

const { Toolbar } = InterfaceDescription;

// --- [OPERATIONS] ----------------------------------------------------------------------

const searchFacts = (failure: unknown) => {
    assertInstanceOf(failure, SearchError);
    return Struct.pick(failure, ['subject', 'reason', 'query', 'candidates']);
};

// --- [FIXTURES] ------------------------------------------------------------------------

const HOLDING = ['rectangle-2'];
const MENU = [['menu', 'document']] as const;
const FILE = Array.append(MENU, ['action', 'new'] as const);
const PANEL = [['panel', 'options']] as const;

const TOOLS = [
    { id: 'select', label: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Select a shape' },
    { id: 'pen', label: 'Pen', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' },
    { id: 'hand', label: 'Hand', shortcut: { key: 'h', modifiers: [] }, help: 'Pan the view' },
] as const;

const recordingSource = (root: typeof InterfaceDescription.LocatorPath.Type, kind: InterfaceDescription['containers'][number]['kind'], operated: Ref.Ref<readonly (typeof InterfaceDescription.Operation.Type)[]>) =>
    new InterfaceSource({
        roots: Effect.succeed([root]),
        describe: ({ within }: { readonly within?: typeof InterfaceDescription.LocatorPath.Type }) => Effect.succeed(InterfaceDescription.make({ containers: [{ locator: within ?? root, kind, controls: [] }] })),
        operate: (operation: typeof InterfaceDescription.Operation.Type) => Ref.update(operated, Array.append(operation)),
    });

const toolbarSource = Effect.fnUntraced(function* (script: readonly (typeof TOOLS)[number][] = []) {
    const current = yield* Ref.make<(typeof TOOLS)[number]>(TOOLS[0]);
    return {
        current,
        source: InterfaceSource.toolbar({
            activeTool: Ref.get(current),
            tools: Effect.succeed(TOOLS),
            selectTool: (id) =>
                Array.findFirst(TOOLS, (tool) => tool.id === id && id !== 'hand').pipe(
                    Option.map((tool) => Ref.set(current, tool)),
                    Effect.transposeOption,
                ),
            changes: Stream.mapEffect(Stream.fromIterable(script), (tool) => Ref.set(current, tool)),
            pointer: Effect.succeed({ holding: HOLDING }),
        }),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('InterfaceSource.toolbar', () => {
    it.effect(
        'describes the active tool as the host reads it, over its listing',
        Effect.fnUntraced(function* () {
            const source = InterfaceSource.toolbar({ activeTool: Effect.succeed({ id: 'pen', label: 'Live Pen', shortcut: { key: 'b', modifiers: ['option'] } }), tools: Effect.succeed(TOOLS), selectTool: () => Effect.void, pointer: Effect.succeed({ holding: HOLDING }) });
            assert.deepStrictEqual(yield* source.roots, [Toolbar.root]);
            assert.deepStrictEqual(yield* source.describe({ within: Toolbar.root }), {
                containers: [
                    {
                        locator: Toolbar.root,
                        kind: 'toolbar',
                        controls: [
                            {
                                locator: Toolbar.choice,
                                label: { text: 'tool' },
                                kind: 'choice',
                                selected: 'attribute',
                                value: { _tag: 'text', value: 'Live Pen' },
                                options: [
                                    { locator: Toolbar.tool('select'), label: 'Selection', shortcut: { key: 'v', modifiers: ['shift'] }, help: 'Select a shape' },
                                    { locator: Toolbar.tool('pen'), label: 'Live Pen', shortcut: { key: 'b', modifiers: ['option'] }, help: 'Draw a path' },
                                    { locator: Toolbar.tool('hand'), label: 'Hand', shortcut: { key: 'h', modifiers: [] }, help: 'Pan the view' },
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
            assert.deepStrictEqual(searchFacts(yield* Effect.flip(source.describe({ within: PANEL }))), { subject: 'toolbar container', reason: { _tag: 'Missing' }, query: Formatter.format(PANEL), candidates: [Formatter.format(Toolbar.root)] });
        }),
    );

    it.effect.each([
        { name: 'its option', press: { _tag: 'press', locator: Toolbar.tool('pen') } },
        { name: 'its label in the choice', press: { _tag: 'press', locator: Toolbar.choice, to: 'Pen' } },
    ] as const)(
        'selects a listed tool by $name',
        Effect.fnUntraced(function* ({ press }) {
            const { current, source } = yield* toolbarSource();
            yield* source.operate(press);
            assert.strictEqual((yield* Ref.get(current)).id, 'pen');
        }),
    );

    it.effect(
        'refuses a selection the host reads back as another tool',
        Effect.fnUntraced(function* () {
            const { source } = yield* toolbarSource();
            assert.deepStrictEqual(searchFacts(yield* Effect.flip(source.operate({ _tag: 'press', locator: Toolbar.tool('hand') }))), { subject: 'active tool', reason: { _tag: 'Missing' }, query: 'hand', candidates: ['select', 'Selection'] });
        }),
    );

    it.effect.each([
        { name: 'a number as the tool of a choice', press: { _tag: 'press', locator: Toolbar.choice, to: 5 }, tag: 'IllegalArgumentError' },
        { name: 'a value for a tool', press: { _tag: 'press', locator: Toolbar.tool('pen'), to: 'Pen' }, tag: 'IllegalArgumentError' },
        { name: 'a press outside its toolbar', press: { _tag: 'press', locator: PANEL }, tag: 'SearchError' },
    ] as const)(
        'refuses $name',
        Effect.fnUntraced(function* ({ press, tag }) {
            const { current, source } = yield* toolbarSource();
            assert.strictEqual((yield* Effect.flip(source.operate(press)))._tag, tag);
            assert.strictEqual((yield* Ref.get(current)).id, 'select');
        }),
    );

    it.effect(
        'states and selects a tool by its id when the host lists none',
        Effect.fnUntraced(function* () {
            const current = yield* Ref.make('pen');
            const source = InterfaceSource.toolbar({
                activeTool: current.pipe(
                    Ref.get,
                    Effect.map((id) => ({ id, label: 'Displayed tool' })),
                ),
                selectTool: (id) => Ref.set(current, id),
            });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls, [{ locator: Toolbar.choice, label: { text: 'tool' }, kind: 'choice', selected: 'attribute', value: { _tag: 'text', value: 'pen' } }]);
            yield* source.operate({ _tag: 'press', locator: Toolbar.choice, to: 'select' });
            assert.strictEqual(yield* Ref.get(current), 'select');
        }),
    );

    it.effect(
        'describes the options of the active tool under its locator',
        Effect.fnUntraced(function* () {
            const source = InterfaceSource.toolbar({
                activeTool: Effect.succeed(TOOLS[1]),
                selectTool: () => Effect.die('unexpected selection'),
                options: { describe: (tool) => Effect.succeed([{ locator: Array.append(tool, ['number', 'thickness'] as const), kind: 'number', value: { _tag: 'integer', value: '3' } }]), operate: () => Effect.die('unexpected operation') },
            });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls[1], { locator: [...Toolbar.tool('pen'), ['number', 'thickness']], kind: 'number', value: { _tag: 'integer', value: '3' } });
        }),
    );

    it.effect.each([
        { name: 'sets an option of the active tool by its path below the tool', tool: TOOLS[1], outcome: 'set', calls: [['pen', ['stroke', 'thickness'], 27]] },
        { name: 'refuses an option of an inactive tool', tool: TOOLS[0], outcome: { subject: 'current tool option', reason: { _tag: 'Missing' }, query: 'pen', candidates: ['select'] }, calls: [] },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ tool, outcome, calls }) {
            const operate = Spy.effect((_id: string, _path: readonly string[], _to: unknown) => Effect.void);
            const source = InterfaceSource.toolbar({ activeTool: Effect.succeed(tool), selectTool: () => Effect.die('unexpected selection'), options: { describe: () => Effect.succeed([]), operate } });
            const read = yield* Effect.match(source.operate({ _tag: 'press', locator: [...Toolbar.tool('pen'), ['group', 'stroke'], ['number', 'thickness']], to: 27 }), { onSuccess: () => 'set', onFailure: searchFacts });
            assert.deepStrictEqual<unknown>(read, outcome);
            assert.deepStrictEqual<unknown>(Spy.runs(operate).map(Struct.get('args')), calls);
        }),
    );

    it.effect(
        'draws on the canvas in document coordinates, keeping pressure, tilt, and modifiers',
        Effect.fnUntraced(function* () {
            const frame = [
                [10, 20],
                [100, 60],
            ] as const;
            const apply = Spy.effect((_input: typeof Action.PointerInput.Type) => Effect.succeed({ member: 'draw', approximated: ['pressure'] }));
            const source = InterfaceSource.toolbar({ activeTool: Effect.succeed(TOOLS[0]), selectTool: () => Effect.void, canvas: { view: Effect.succeedSome({ frame, transform: [2, -1, 3, 4, 7, -9] }), apply } });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls[1], { locator: Toolbar.canvas, kind: 'region', label: { text: 'canvas' }, frame });
            const route = yield* source.operate({
                _tag: 'pointer',
                locator: Toolbar.canvas,
                input: {
                    pointer: { at: [13, 25], pressure: 0.25, tilt: [-0.5, 0.7], rotation: 15 },
                    path: [
                        { at: [9, 23], pressure: 0.75, tilt: [0.1, -0.6], tangentialPressure: -0.1 },
                        { at: [16, 19], pressure: 0.9, tilt: [0.2, -0.3], absoluteZ: 5 },
                    ],
                    modifiers: ['shift'],
                },
            });
            assert.deepStrictEqual(route, { _tag: 'source', member: 'draw', approximated: ['pressure'] });
            assert.deepStrictEqual(Spy.runs(apply).map(Struct.get('args')), [
                [
                    {
                        pointer: { at: [28, 8], pressure: 0.25, tilt: [-0.5, 0.7], rotation: 15 },
                        path: [
                            { at: [14, 4], pressure: 0.75, tilt: [0.1, -0.6], tangentialPressure: -0.1 },
                            { at: [16, -19], pressure: 0.9, tilt: [0.2, -0.3], absoluteZ: 5 },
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
            const source = InterfaceSource.toolbar({ activeTool: Effect.succeed(TOOLS[0]), selectTool: () => Effect.void, canvas: { view: Effect.succeedNone, apply: () => Effect.die('unexpected drawing') } });
            assert.deepStrictEqual((yield* source.describe({})).containers[0]?.controls.map(Struct.get('locator')), [Toolbar.choice]);
        }),
    );

    it.effect.each([
        { name: 'without an open document', locator: Toolbar.canvas, tag: 'NoSuchElementError' },
        { name: 'outside the canvas', locator: PANEL, tag: 'SearchError' },
    ] as const)(
        'refuses a pointer $name',
        Effect.fnUntraced(function* ({ locator, tag }) {
            const source = InterfaceSource.toolbar({ activeTool: Effect.succeed(TOOLS[0]), selectTool: () => Effect.void, canvas: { view: Effect.succeedNone, apply: () => Effect.die('unexpected drawing') } });
            assert.strictEqual((yield* Effect.flip(source.operate({ _tag: 'pointer', locator, input: { pointer: { at: [20, 30] }, modifiers: [] } })))._tag, tag);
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
                activeTool: read.pipe(Ref.get, Effect.flatMap(Effect.fromResult)),
                selectTool: () => Effect.void,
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
            assert.deepStrictEqual(searchFacts(yield* Effect.flip(merged.operate({ _tag: 'press', locator: Toolbar.choice }))), { subject: 'interface source root', reason: { _tag: 'Missing' }, query: Formatter.format(Toolbar.root), candidates: [Formatter.format(PANEL), Formatter.format(MENU)] });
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
            assert.deepStrictEqual(yield* client.operate({ _tag: 'press', locator: Toolbar.tool('pen') }), { _tag: 'source', member: 'draw', approximated: [] });
        }),
    );

    it.effect(
        'pushes the pointer encoded, without its empty modifiers',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* Stream.runCollect(events), [{ name: 'pointer', target: Option.none(), detail: Option.some({ tool: 'Pen', shortcut: { key: 'p' } }) }]);
        }),
    );
});
