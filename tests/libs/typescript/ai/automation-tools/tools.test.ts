import { assert, it } from '@effect/vitest';
import { AutomationTools } from '@rasm/automation-tools/tools';
import { Action } from '@rasm/macos-automation/action';
import { Duration, Effect, Record, Result, Schema, Struct } from 'effect';
import { TestSchema } from 'effect/testing';
import { FakeApplication } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAct = Schema.decodeUnknownEffect(AutomationTools.tools.act.parametersSchema);
const { view, act, inspect, applications } = Record.map(Struct.pick(AutomationTools.tools, ['view', 'act', 'inspect', 'applications']), ({ parametersSchema }) => new TestSchema.Asserts(parametersSchema).decoding());
const encodeApplications = Schema.encodeEffect(AutomationTools.tools.applications.successSchema);

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, frame, instance, open, window } = FakeApplication;
const canvas = container(1, '["AXWindow","Canvas"]', {
    title: 'Canvas',
    window: window.number,
    children: [
        control(2, '["AXWindow","Canvas","AXButton"]', { text: 'Fill', positional: true, frame: window.frame, value: { _tag: 'text', value: 'solid' } }),
        control(3, '["AXWindow","Canvas","AXCheckBox"]', { text: 'Fill Alpha', label: { text: 'Fill Alpha', source: 'recognized' }, kind: 'toggle', value: { _tag: 'bool', value: true } }),
    ],
});
const drawing = Effect.fnUntraced(function* (client: NonNullable<Parameters<typeof open>[0]>['client'] = {}) {
    const application = yield* open({ read: () => Effect.succeed({ sequence: 1, elements: [canvas] }), client });
    return { ...application, opened: yield* application.call('applications', { action: 'open', application: instance.instance }) };
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DECODING]

it.effect.each([
    { input: { duration: 300, annotations: true }, refusal: 'not taken with annotations, text, or of:"object"\n  at ["duration"]' },
    { input: { duration: 300, text: true }, refusal: 'not taken with annotations, text, or of:"object"\n  at ["duration"]' },
    { input: { duration: 300, of: 'object', id: 'rectangle' }, refusal: 'not taken with annotations, text, or of:"object"\n  at ["duration"]' },
    { input: { text: true, of: 'object', id: 'rectangle' }, refusal: 'not taken with of:"object"\n  at ["text"]' },
    { input: { annotations: true, of: 'object', id: 'rectangle' }, refusal: 'not taken with of:"object"\n  at ["annotations"]' },
    { input: { movie: 'file:///synthetic/recording.mov' }, refusal: 'takes duration\n  at ["movie"]' },
    { input: { keyFrameLimit: 2 }, refusal: 'takes duration\n  at ["keyFrameLimit"]' },
    { input: { of: 'document' }, refusal: 'required with of:"document" or of:"object"\n  at ["id"]' },
    { input: { of: 'object' }, refusal: 'required with of:"document" or of:"object"\n  at ["id"]' },
    { input: { id: 'file:///synthetic/board.sketch' }, refusal: 'takes of:"document" or of:"object"\n  at ["id"]' },
    { input: { in: 7 }, refusal: 'takes a rectangle in of\n  at ["in"]' },
    { input: { of: 'front', space: 'screen' }, refusal: 'takes a rectangle in of\n  at ["space"]' },
    { input: { duration: 300, movie: 'https://example.com/clip.mov' }, refusal: 'Expected absolute file path or file URL\n  at ["movie"]' },
    { input: { of: [0, 0, 0, 12] }, refusal: 'Expected rectangle [x, y, width, height] with positive size\n  at ["of"]' },
    { input: { of: [0, 0, 11, 0] }, refusal: 'Expected rectangle [x, y, width, height] with positive size\n  at ["of"]' },
    { input: { of: [0, 0, -5, 12] }, refusal: 'Expected rectangle [x, y, width, height] with positive size\n  at ["of"]' },
])('refuses a view of $input, naming the field it leaves unread or lacks', ({ input, refusal }) => view.failEffect(input, refusal));

it.effect.each([
    { input: { application: 'Sketchbook', documents: ['/synthetic/draft.sketch'] }, refusal: 'takes action:"open" or action:"list" without application\n  at ["documents"]' },
    { input: { action: 'close', documents: ['/synthetic/draft.sketch'] }, refusal: 'takes action:"open" or action:"list" without application\n  at ["documents"]' },
    { input: { arguments: ['--safe'], quitMode: 'saving' }, refusal: 'takes action:"open"\n  at ["arguments"]\ntakes action:"close"\n  at ["quitMode"]' },
    { input: { action: 'open', application: 'Sketchbook', wait: 300 }, refusal: 'takes action:"close"\n  at ["wait"]' },
    { input: { action: 'open', documents: [] }, refusal: 'required without documents\n  at ["application"]' },
])('refuses applications given $input, naming the requests that read the field', ({ input, refusal }) => applications.failEffect(input, refusal));

it.effect('lets a request state a switch it does not read as off', () => applications.succeedEffect({ action: 'close', application: 'Sketchbook', activate: false, installed: false }));

it.effect.each([
    { input: { at: [10, 20], find: 'Brush', from: 20 }, refusal: 'requires a semantic read\n  at ["find"]\nrequires a collection reference or path\n  at ["from"]' },
    { input: { diagnostics: {}, find: 'Snap' }, refusal: 'use diagnostics alone\n  at ["diagnostics"]' },
    { input: { space: 'screen', parameterized: { _tag: 'screenPointForLayoutPoint', point: [7, 8] } }, refusal: 'takes a hit point or a screen point parameter\n  at ["space"]' },
    { input: { from: 20 }, refusal: 'requires a collection reference or path\n  at ["from"]' },
    { input: { wait: 0 }, refusal: 'Expected a value greater than 0\n  at ["wait"]' },
])('refuses an inspect of $input, naming the field', ({ input, refusal }) => inspect.failEffect(input, refusal));

it.effect.each([
    { input: { at: [10, 20], in: 7, space: 'screen' }, expected: { at: [10, 20], in: 7, space: 'screen' } },
    { input: { in: 5, from: 20, wait: 1 }, expected: { in: 5, from: 20, wait: Duration.millis(1) } },
] as const)('takes an inspect of $input', ({ input, expected }) => inspect.succeedEffect(input, expected));

it.effect.each([
    { offered: 'every subject', offering: view },
    { offered: 'no object', offering: new TestSchema.Asserts(AutomationTools.viewWithoutObjects.parametersSchema).decoding() },
])('takes a labeled picture of a document where view offers $offered', ({ offering }) => offering.succeedEffect({ of: 'document', id: 'file:///synthetic/board.sketch', annotations: true }));

it.effect('takes a recording longer than a minute, of a rectangle left of the main display, into a file', () =>
    view.succeedEffect(
        { of: [-30, 0, 11, 12], in: 7, space: 'screen', duration: 90_000, keyFrameLimit: 3, movie: '/synthetic/drawing.mov', annotations: false, text: false },
        { of: [-30, 0, 11, 12], in: 7, space: 'screen', duration: Duration.seconds(90), keyFrameLimit: 3, movie: new URL('file:///synthetic/drawing.mov'), annotations: false, text: false },
    ),
);

it.effect.each([
    { input: { steps: [] }, label: 'empty steps', path: '["steps"]' },
    { input: { steps: [{ pointer: [1] }] }, label: '1-element pointer sample', path: '["steps"][0]["pointer"]' },
    { input: { steps: [{ pointer: [1, 2, 3, 4] }] }, label: '4-element pointer sample', path: '["steps"][0]["pointer"]' },
    { input: { steps: [{ pointer: [1, 2, 3, 4, 5, 6] }] }, label: '6-element pointer sample', path: '["steps"][0]["pointer"]' },
    { input: { steps: [{ modifiers: [], hold: 50 }] }, label: 'empty hold modifiers', path: '["steps"][0]["modifiers"]' },
    { input: { steps: [{ key: 65_535 }] }, label: 'key code no keyboard has', path: '["steps"][0]["key"]' },
])('rejects invalid act input ($label) at $path', ({ input, path }) =>
    Effect.gen(function* () {
        const error = yield* Effect.flip(decodeAct(input));
        assert.include(error.message, `at ${path}`);
    }),
);

it.effect.each([[1, 2] as const, [1, 2, 0.5] as const, [1, 2, 0.5, 0.1, -0.2] as const])('accepts valid pointer sample length: %j', (pointer) => act.succeedEffect({ steps: [{ pointer }] }, { steps: [{ _tag: 'pointer', pointer, modifiers: [] }] }));

it.effect('takes the last key code a keyboard has, and the lift of a pixel scroll', () =>
    act.succeedEffect(
        { steps: [{ key: 65_534 }, { pointer: 3, by: [0, 0], edge: 'up' }] },
        {
            steps: [
                { _tag: 'key', key: 65_534, modifiers: [] },
                { _tag: 'pointer', pointer: 3, by: [0, 0], edge: 'up', modifiers: [] },
            ],
        },
    ),
);

it.effect.each([
    { to: 'copied', expected: 'copied' },
    { to: { _tag: 'styled', value: 'copied', html: '<b>copied</b>' }, expected: { _tag: 'styled', value: 'copied', html: '<b>copied</b>' } },
    { to: { _tag: 'files', urls: ['/synthetic/a.png', 'file:///synthetic/b.pdf'] }, expected: { _tag: 'files', urls: [new URL('file:///synthetic/a.png'), new URL('file:///synthetic/b.pdf')] } },
    { to: { _tag: 'image', data: 'iVBORw==' }, expected: { _tag: 'image', data: Uint8Array.of(137, 80, 78, 71) } },
] as const)('takes $to to copy, files by path', ({ to, expected }) => act.succeedEffect({ steps: [{ at: 12, to }] }, { steps: [{ _tag: 'press', at: 12, to: expected }] }));

// --- [ENCODING]

it.effect.each([
    {
        state: 'nominal',
        reading: { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_NORMAL', freePercentage: 61 }, thermal: 'kOSThermalPressureLevelNominal', loadAdvisory: { user: 'kIOSystemLoadAdvisoryLevelOK', battery: 'kIOSystemLoadAdvisoryLevelGreat' }, lowPowerMode: false },
        expected: { memory: { freePercentage: 61 } },
    },
    {
        state: 'degraded',
        reading: { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 14 }, thermal: 'kOSThermalPressureLevelHeavy', loadAdvisory: { user: 'kIOSystemLoadAdvisoryLevelBad', battery: 'kIOSystemLoadAdvisoryLevelGreat' }, lowPowerMode: true },
        expected: { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 14 }, thermal: 'kOSThermalPressureLevelHeavy', loadAdvisory: { user: 'kIOSystemLoadAdvisoryLevelBad' }, lowPowerMode: true },
    },
] as const)('shows of a $state pressure reading only what departs from nominal', ({ reading, expected }) =>
    Effect.gen(function* () {
        const { pressure } = yield* encodeApplications({ pressure: Result.succeed(reading) });
        assert.deepStrictEqual(pressure, expected);
    }),
);

it.effect('leaves tag, locator and position out of an element, and flattens its plain label and scalar value, in a tree as in a search', () =>
    Effect.gen(function* () {
        const { call } = yield* drawing();
        const elements = [
            { ref: 2, kind: 'action', label: 'Fill', frame: window.frame, value: 'solid' },
            { ref: 3, kind: 'toggle', label: { text: 'Fill Alpha', source: 'recognized' }, value: true },
        ];
        assert.deepStrictEqual((yield* call('inspect')).value, { tree: { sequence: 1, elements: [{ ref: 1, kind: 'window', title: 'Canvas', window: 7, children: elements }] } });
        assert.deepStrictEqual((yield* call('inspect', { find: 'Fill' })).value['items'], elements);
    }),
);

it.effect('hides the locator of the clipboard an act observes, its content kept', () =>
    Effect.gen(function* () {
        const pasteboard = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'cobalt' } });
        const { call } = yield* drawing({ act: () => Effect.succeed({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'accepted' }))], state: instance.state, pasteboard: Result.succeed(pasteboard), released: [] }) });
        const { value } = yield* call('act', { steps: [{ at: 2 }], observe: ['pasteboardText'] });
        assert.deepStrictEqual(value['pasteboard'], { types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'cobalt' } });
    }),
);

it.effect('leaves out launch facts of an application already running, and elements of a view that opened no menu', () =>
    Effect.gen(function* () {
        const { call, opened } = yield* drawing({ capture: () => Effect.succeed({ frames: [Result.succeed(frame)] }) });
        assert.deepStrictEqual(new Set(Struct.keys(opened.value)), new Set(['target', 'tree']));
        assert.deepStrictEqual(Struct.keys((yield* call('view', { of: 2 })).value), ['captures']);
    }),
);
