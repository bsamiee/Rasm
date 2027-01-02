import { assert, expect, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf, assertUndefined } from '@effect/vitest/utils';
import type { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { AutomationToolsError } from '@rasm/automation-tools/errors';
import { Target } from '@rasm/automation-tools/target';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Array, Effect, Fiber, Number, Option, Queue, Ref, Result, Schema, Struct } from 'effect';
import { McpSchema } from 'effect/ai';
import { TestClock } from 'effect/testing';
import { FakeApplication } from '#/fake-application';

// --- [TYPES] ---------------------------------------------------------------------------

type Application = Effect.Success<ReturnType<typeof FakeApplication.open>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeImages = Schema.decodeUnknownEffect(Schema.NonEmptyArray(Schema.Struct({ instance: Instance.fields.instance, frames: Schema.Tuple([Schema.Struct({ image: Schema.String.check(Schema.isUUID()) })]) })));

const pictures = (content: McpSchema.CallToolResult['content']) => content.flatMap((block) => (block.type === 'image' ? [block.data] : []));

const pixels = (options: Parameters<ApplicationInterface['screenPointOf']>[0]) => Effect.scoped(Effect.flatMap(Target.use(Struct.get('current')), (selected) => selected.screenPointOf(options)));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, frame, instance, open, window, withSupervisor } = FakeApplication;
const render = ({ application }: ApplicationInterface, id: string) => Effect.succeed({ image: frame.png, title: `${application.name} · ${id}` });
const picture = Struct.omit(frame, ['png']);
const imageId: unknown = expect.any(String);
const panel = { ...window, number: 5, kind: 'panel' as const };
const prompt = { ...window, number: 9, prompting: true, kind: 'dialog' as const };
const annotationStyle = { fillColor: { red: 0.5, green: 0.25, blue: 0, alpha: 0.75 }, textColor: { red: 1, green: 1, blue: 0 }, fontSize: 17 };
const labelPolicy = { margin: 0, maxConcurrent: 3, maxWords: 4, instructions: 'Name each tool' };
const labels = [
    { frame: window.frame, label: '2', window: 7 },
    { frame: window.frame, label: '6', window: 12 },
    { frame: window.frame, label: '4', window: 8 },
    { frame: window.frame, label: '9' },
];

const shows = (...windows: readonly (typeof window)[]) => Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows });
const showing = (...windows: readonly (typeof window)[]) => Instance.Watched.make(Struct.assign(instance, { state: shows(...windows) }));

const viewing = Effect.fnUntraced(function* ({ client, ...options }: NonNullable<Parameters<typeof open>[0]> = {}, watched: typeof instance = instance) {
    const requests = yield* Ref.make<readonly Pick<Capture, 'source' | 'mode'>[]>([]);
    const image = Capture.fields.source.match({
        region: (region) => ({ frame: region.frame, width: 60, height: 40, windows: [region.window ?? window.number] }),
        windows: ({ numbers }) => ({ windows: numbers, frame: Instance.windows(watched.state).find((each) => each.number === numbers[0])?.frame ?? window.frame }),
        element: () => ({}),
    });
    const application = yield* open({ running: [watched], ...options, client: { watch: () => Effect.succeed(watched), capture: ({ source, mode }) => Ref.update(requests, Array.append({ source, mode })).pipe(Effect.as({ frames: [Result.succeed({ ...frame, ...image(source) })] })), ...client } });
    const choose = application.call('applications', { action: 'open', application: watched.instance });
    const { handle } = yield* choose;
    return {
        ...application,
        handle,
        choose,
        view: (parameters: Parameters<typeof application.call>[1] = {}) => application.call('view', parameters),
        points: (given: Partial<Parameters<ApplicationInterface['screenPointOf']>[0]> = {}) => Effect.map(application.run(pixels({ state: watched.state, ...given })), Struct.get('value')),
        sources: Effect.map(Ref.get(requests), Array.map(Struct.get('source'))),
        modes: Effect.map(Ref.get(requests), Array.map(Struct.get('mode'))),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PIXELS]

it.effect('places a pixel of a shown window on the screen, its far corner only where the caller includes edges', () =>
    Effect.gen(function* () {
        const { points, view } = yield* viewing();
        yield* view();
        const value = yield* points();
        assert.deepStrictEqual(value([25, 60]), Result.succeed({ point: [150, 320], windows: [7], window: Option.some(7) }));
        assert.deepStrictEqual(value([120, 80], Number.isLessThanOrEqualTo), Result.succeed({ point: [340, 360], windows: [7], window: Option.some(7) }));
        const beyond = (
            [
                [120, 0],
                [0, 80],
                [-1, 10],
            ] as const
        ).map((pixel) => Result.getOrThrow(Result.flip(value(pixel))));
        assert.deepStrictEqual(
            beyond.map(({ _tag, message }) => [_tag, message]),
            [
                ['InvalidParams', 'point 120,0 outside image of 120 by 80 pixels'],
                ['InvalidParams', 'point 0,80 outside image of 120 by 80 pixels'],
                ['InvalidParams', 'point -1,10 outside image of 120 by 80 pixels'],
            ],
        );
    }),
);

it.effect.each([
    { subject: 'a second window', second: { of: 8 }, point: [150, 260] },
    { subject: 'a rectangle of a second window', second: { of: [160, 240, 120, 80], in: 8, space: 'screen' }, point: [210, 300] },
] as const)('asks whether a pixel counts in the window shown or in $subject, and takes the one named', ({ second, point }) =>
    Effect.gen(function* () {
        const watched = showing(window, { ...window, number: 8, container: 2 });
        const { points, view } = yield* viewing({}, watched);
        yield* view({ of: 7 });
        yield* view(second);
        const unnamed = yield* points();
        const refusal = Result.getOrThrow(Result.flip(unnamed([25, 60])));
        assertInstanceOf(refusal, McpSchema.InvalidParams);
        assert.strictEqual(refusal.message, 'in required among images of windows 7 and 8');
        const secondWindow = yield* points({ container: 8 });
        assert.deepStrictEqual(secondWindow([25, 30]), Result.succeed({ point: [...point], windows: [8], window: Option.some(8) }));
    }),
);

it.effect('counts a pixel in the last whole window after a rectangle of it was shown, and in the rectangle where its image is named', () =>
    Effect.gen(function* () {
        const { points, sources, view } = yield* viewing();
        yield* view();
        const { value } = yield* view({ of: [60, 40, 60, 40] });
        const [{ frames }] = yield* decodeImages(value['captures']);
        assert.deepStrictEqual((yield* sources)[1], {
            _tag: 'region',
            window: window.number,
            frame: [
                [220, 280],
                [120, 80],
            ],
        });
        const whole = yield* points();
        const rectangle = yield* points({ space: frames[0].image });
        assert.deepStrictEqual(Result.getOrThrow(whole([25, 60])).point, [150, 320]);
        assert.deepStrictEqual(Result.getOrThrow(rectangle([25, 10])).point, [270, 300]);
    }),
);

it.effect('counts a pixel in the newest of the rectangles shown of a window no image shows whole', () =>
    Effect.gen(function* () {
        const { points, view } = yield* viewing();
        yield* view({ of: [100, 200, 60, 40], space: 'screen' });
        yield* view({ of: [220, 280, 120, 80], space: 'screen' });
        const value = yield* points();
        assert.deepStrictEqual(Result.getOrThrow(value([25, 10])).point, [270, 300]);
    }),
);

it.effect.each([
    { change: 'moved', state: shows({ ...window, frame: [[101, 200], window.frame[1]] }) },
    { change: 'closed', state: shows() },
])('refuses a pixel of a window $change since its image was shown', ({ state }) =>
    Effect.gen(function* () {
        const { points, view } = yield* viewing();
        yield* view();
        const value = yield* points({ state });
        const error = Result.getOrThrow(Result.flip(value([25, 60])));
        assertInstanceOf(error, AutomationToolsError);
        assert.deepStrictEqual(error.reason, { _tag: 'StaleImage', windows: [7] });
    }),
);

it.effect.each([
    { change: 'its process left the list', happen: ({ list }: Application) => list([]) },
    { change: 'the list could not be read', happen: ({ refuse }: Application) => refuse(AutomationError.of({ _tag: 'notOnConsole' }, 'instances')) },
    { change: 'its window moved', happen: ({ list }: Application) => list([showing({ ...window, frame: [[101, 200], window.frame[1]] })]) },
])('shows a picture but takes no pixel of it where, during its capture, $change', ({ happen }) =>
    Effect.gen(function* () {
        const during = yield* Ref.make(Effect.void);
        const application = yield* viewing({ client: { capture: () => Effect.as(Effect.flatten(Ref.get(during)), { frames: [Result.succeed(frame)] }) } });
        const { choose, list, view } = application;
        yield* Ref.set(during, happen(application));
        const interrupted = yield* view();
        assert.deepStrictEqual(interrupted.value['captures'], [{ instance: instance.instance, frames: [picture] }]);
        assert.deepStrictEqual(pictures(interrupted.content), [frame.png]);
        yield* Ref.set(during, Effect.void);
        yield* list([instance]);
        yield* choose;
        const recovered = yield* view();

        expect(recovered.value['captures']).toStrictEqual([{ instance: instance.instance, frames: [{ ...picture, image: imageId }] }]);

        assert.deepStrictEqual(pictures(recovered.content), [frame.png]);
    }),
);

// --- [CAPTURES]

it.effect.each([
    { parameters: {}, mode: { annotations: [], text: false }, expectedReads: 0 },
    { parameters: { text: true }, mode: { annotations: [], text: true }, expectedReads: 0 },
    { parameters: { names: true }, mode: { annotations: [], names: true, text: false }, expectedReads: 0 },
    { parameters: { names: labelPolicy }, mode: { annotations: [], names: true, labelPolicy, text: false }, expectedReads: 0 },
    { parameters: { of: window.number }, mode: { annotations: [], text: false }, expectedReads: 0 },
    { parameters: { of: 1 }, mode: { annotations: [], text: false }, expectedReads: 0 },
    { parameters: { of: 'all' }, mode: { annotations: [], text: false }, expectedReads: 0 },
    { parameters: { of: 'all', annotations: true }, mode: { annotations: labels, text: false }, expectedReads: 1 },
    { parameters: { annotations: true }, mode: { annotations: labels, text: false }, expectedReads: 1 },
    { parameters: { annotations: annotationStyle, names: labelPolicy, text: true }, mode: { annotations: labels, annotationStyle, names: true, labelPolicy, text: true }, expectedReads: 1 },
] as const)('captures the selected windows for $parameters with $expectedReads additional interface reads', ({ parameters, mode, expectedReads }) =>
    Effect.gen(function* () {
        const elements = [
            container(1, 'main', { title: 'Canvas', window: 7, children: [control(2, 'brush', { text: 'Brush', frame: window.frame }), container(5, 'menu', { title: 'File', kind: 'menu', window: 12, children: [control(6, 'new', { text: 'New', frame: window.frame })] })] }),
            container(3, 'copy', { title: 'Canvas copy', window: 8, children: [control(4, 'pen', { text: 'Pen', frame: window.frame })] }),
            container(8, 'status', { title: 'Status', kind: 'statusItem', children: [control(9, 'item', { text: 'Item', frame: window.frame })] }),
        ];
        const reads = yield* Ref.make(0);
        const watched = showing(window, { ...window, number: 8, presented: false }, { ...window, number: 9 });
        const { view, modes, sources } = yield* viewing({ read: (scope) => Effect.as(Ref.update(reads, Number.increment), { sequence: 11, elements: scope._tag === 'application' ? elements : [] }) }, watched);
        const opened = yield* Ref.get(reads);
        const { value, content } = yield* view(parameters);
        assert.strictEqual((yield* Ref.get(reads)) - opened, expectedReads);
        const windows: Array.NonEmptyReadonlyArray<number> = 'of' in parameters && parameters.of === 'all' ? [7, 9] : [7];
        assert.deepStrictEqual(yield* sources, [{ _tag: 'windows', numbers: windows }]);
        assert.deepStrictEqual(yield* modes, [{ _tag: 'still', ...mode }]);

        expect(value).toStrictEqual({ captures: [{ instance: instance.instance, frames: [{ ...picture, windows, image: imageId }] }] });

        assert.deepStrictEqual(pictures(content), [frame.png]);
    }),
);

it.effect('shows the windows it could capture beside the failure of another, and takes pixels of those alone', () =>
    Effect.gen(function* () {
        const copy: typeof window = { ...window, number: 9, container: 2, frame: [[400, 200], window.frame[1]] };
        const watched = showing(window, copy);
        const frames = [Result.fail(AutomationError.of({ _tag: 'noBackingStore' }, 'window 7')), Result.succeed({ ...frame, frame: copy.frame, windows: [copy.number] })];
        const { points, view } = yield* viewing({ client: { capture: () => Effect.succeed({ frames }) } }, watched);
        const { value, content } = yield* view({ of: 'all' });

        expect(value['captures']).toStrictEqual([{ instance: instance.instance, frames: [{ $error: { _tag: 'AutomationError', reason: 'noBackingStore', values: [], message: 'window 7 no backing store' } }, { ...picture, frame: copy.frame, windows: [9], image: imageId }] }]);

        assert.deepStrictEqual(pictures(content), [frame.png]);
        const toScreen = yield* points();
        assert.deepStrictEqual(toScreen([25, 60]), Result.succeed({ point: [450, 320], windows: [9], window: Option.some(9) }));
    }),
);

it.effect.each([
    { subject: 'a button without a menu', button: {}, report: {} },
    { subject: 'an unanswered menu', button: { opens: 5 }, report: { unreadable: [{ _tag: 'AutomationError', reason: 'unanswered', values: [], message: 'menu unanswered' }] } },
])('shows the opener with only the applicable failure for $subject', ({ button, report }) =>
    Effect.gen(function* () {
        const main = container(1, 'main', { title: 'Canvas', window: window.number, children: [control(2, 'file', { text: 'File', ...button })] });
        const { view } = yield* viewing({ read: (scope) => (scope._tag === 'menu' ? AutomationError.of({ _tag: 'unanswered' }, 'menu') : Effect.succeed({ sequence: 1, elements: [main] })) });
        const { value, content } = yield* view({ of: 2 });
        assert.deepStrictEqual(pictures(content), [frame.png]);

        expect(value).toStrictEqual({ captures: [{ instance: instance.instance, frames: [{ ...picture, image: imageId }] }], ...report });
    }),
);

it.effect('recovers only references printed over the captured pixels when their numbers are also window numbers', () =>
    Effect.gen(function* () {
        const copy: typeof window = { ...window, number: 8, container: 2, frame: [[400, 200], window.frame[1]] };
        const original = showing(window, copy, { ...window, number: 9, container: 3 }, { ...window, number: 10, container: 4 });
        const session = yield* Ref.make(original);
        const { view, sources, list } = yield* viewing(
            {
                read: () =>
                    Effect.map(Ref.get(session), (active) => ({
                        sequence: 1,
                        elements: [
                            container(1, 'main', { title: 'Canvas', window: 7, children: [control(9, 'hidden', { text: 'Hidden', frame: copy.frame })] }),
                            container(2, 'copy', {
                                title: 'Copy',
                                window: 8,
                                children: [
                                    control(active === original ? 7 : 12, 'draw', { text: 'Draw', frame: copy.frame }),
                                    control(10, 'outside', {
                                        text: 'Outside',
                                        frame: [
                                            [500, 600],
                                            [10, 20],
                                        ],
                                    }),
                                ],
                            }),
                        ],
                    })),
                client: { watch: () => Ref.get(session), intern: ({ locators }) => Effect.succeed(locators.map((locator) => (locator === 'draw' ? 12 : 99))) },
            },
            original,
        );
        yield* view({ of: 8, annotations: true });
        const replacement = Instance.Watched.make({ ...original, referenceScope: '00000000-0000-4000-8000-000000000043' });
        yield* Ref.set(session, replacement);
        yield* list([replacement]);
        const explicit = { _tag: 'window', id: 7 };
        yield* Effect.forEach([7, explicit, 9, 10, 8], (of) => view({ of }), { discard: true });
        yield* view({ of: [25, 10, 20, 5], in: 7 });
        yield* view({ of: [25, 10, 20, 5], in: explicit });
        assert.deepStrictEqual(yield* sources, [
            { _tag: 'windows', numbers: [8] },
            { _tag: 'element', ref: 12 },
            { _tag: 'windows', numbers: [7] },
            { _tag: 'windows', numbers: [9] },
            { _tag: 'windows', numbers: [10] },
            { _tag: 'windows', numbers: [8] },
            {
                _tag: 'region',
                window: 8,
                frame: [
                    [450, 220],
                    [40, 10],
                ],
            },
            {
                _tag: 'region',
                window: 7,
                frame: [
                    [150, 220],
                    [40, 10],
                ],
            },
        ]);
    }),
);

it.effect('reports the seconds recorded to a client that asks for progress, until the recording ends', () =>
    withSupervisor(function* (settle) {
        const { client, handle } = yield* viewing({ client: { capture: ({ mode }) => Effect.as(Effect.sleep(mode._tag === 'recording' ? mode.duration : 0), { frames: [Result.succeed(frame)] }) } });
        const recording = yield* Effect.forkChild(client.callTool({ name: 'view', arguments: { handle, duration: 2500 }, _meta: { progressToken: 'clip' } }));
        yield* settle;
        yield* TestClock.adjust('1 second');
        yield* TestClock.adjust('1 second');
        yield* settle;
        assertUndefined(recording.pollUnsafe());
        yield* TestClock.adjust('500 millis');
        assert.deepStrictEqual(pictures((yield* Fiber.join(recording)).content), [frame.png]);
        assert.deepStrictEqual<unknown>(
            Array.map(yield* Queue.clear(client.notifications), Struct.get('payload')),
            [0, 1, 2].map((progress) => ({ progressToken: 'clip', progress, total: 2.5, message: `recorded ${progress} of 2.5 s` })),
        );
    }),
);

it.effect.each([{ duration: 200 }, { text: true }, { annotations: true }, { names: true }, { annotations: annotationStyle }, { names: labelPolicy }])('refuses %j of the whole screen, which no target is held for', (parameters) =>
    Effect.gen(function* () {
        const { call } = yield* open({ read: () => Effect.die(new Error('unexpected interface lookup')) });
        const { message } = yield* Effect.flip(call('view', { of: 'all', ...parameters }));
        assert.strictEqual(message, 'of:"all" without a target takes no annotations, duration, names or text');
    }),
);

it.effect('shows the whole screen without an image reference when no target is held', () =>
    Effect.gen(function* () {
        const { call } = yield* open({ client: { screen: () => Effect.succeed({ frames: [Result.succeed(frame)] }) } });
        const { value, content } = yield* call('view', { of: 'all' });
        assert.deepStrictEqual(value, { captures: [{ frames: [picture] }] });
        assert.deepStrictEqual(pictures(content), [frame.png]);
    }),
);

it.effect.each([
    { case: 'a prompt above the window', stack: [panel, prompt, window], numbers: [9, 12] },
    { case: 'a window above the prompt', stack: [panel, window, prompt], numbers: [7, 12] },
    { case: 'panels alone', stack: [panel], numbers: [5, 12] },
] as const)('shows as front the frontmost window or prompt past the panels above it, with the open menus, for $case', ({ stack, numbers }) =>
    Effect.gen(function* () {
        const { sources, view } = yield* viewing({}, showing(...stack, { ...window, number: 12, kind: 'menu' }));
        yield* view({ of: 'front' });
        assert.deepStrictEqual(yield* sources, [{ _tag: 'windows', numbers }]);
    }),
);

it.effect.each([
    { content: 'windows out of sight', state: shows({ ...window, presented: false, minimized: true }, { ...window, number: 8, presented: false }), refusal: 'Sketchbook not open window 7 minimized, window 8 not presented' },
    { content: 'a status item alone', state: Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, windows: [], statusItems: Result.succeed(1) }), refusal: 'Sketchbook not open no window, a status item inspect lists' },
])('refuses front of a target that has $content, naming what it has', ({ state, refusal }) =>
    Effect.gen(function* () {
        const { view } = yield* viewing({}, Instance.Watched.make(Struct.assign(instance, { state })));
        assert.strictEqual((yield* Effect.flip(view({ of: 'front' }))).message, refusal);
    }),
);

const board = 'file:///synthetic/board.sketch';
const primary = showing({ ...window, document: board }, { ...window, number: 8, document: 'file:///synthetic/other.sketch' });
const secondary = Instance.Watched.make({ ...showing({ ...window, number: 9, document: board }), instance: Instance.fields.instance.make('321@654') });
const left = [
    [110, 210],
    [40, 20],
] as const;
const right = [
    [290, 210],
    [40, 20],
] as const;
const brush = container(1, 'left', { title: 'Board', window: 7, children: [control(2, 'brush', { text: 'Brush', frame: left })] });
const pen = container(1, 'right', { title: 'Board', window: 9, children: [control(3, 'pen', { text: 'Pen', frame: right })] });
const otherFrame = { ...frame, png: frame.png.toReversed(), windows: [9] };
const both = { read: Effect.succeed({ sequence: 1, elements: [pen] }), capture: Effect.succeed({ frames: [Result.succeed(otherFrame)] }), unreadable: undefined, annotations: [{ frame: right, label: '3', window: 9 }], second: { ...picture, windows: [9], image: imageId }, pngs: [frame.png, otherFrame.png] };

it.effect.each([
    { subject: 'documents', toolkit: {}, ...both },
    { subject: 'documents alongside renderable objects', toolkit: { render }, ...both },
    { subject: 'an unreadable interface', toolkit: {}, ...both, read: AutomationError.of({ _tag: 'unanswered' }, 'panel'), annotations: [], unreadable: [{ _tag: 'AutomationError', reason: 'unanswered', values: [], message: 'panel unanswered' }] },
    { subject: 'an unavailable window', toolkit: {}, ...both, capture: AutomationError.of({ _tag: 'noBackingStore' }, 'window 9'), second: { $error: { _tag: 'AutomationError', reason: 'noBackingStore', values: [], message: 'window 9 no backing store' } }, pngs: [frame.png] },
])('keeps document windows, labels and failures with their own process for $subject', ({ toolkit, read, capture, annotations, second, pngs, unreadable }) =>
    Effect.gen(function* () {
        const requested = yield* Ref.make<readonly (Pick<Capture, 'source' | 'mode'> & Pick<Instance, 'instance'>)[]>([]);
        const { call } = yield* open({
            toolkit,
            running: [primary, secondary],
            client: {
                watch: (request) => Effect.succeed(request.instance === secondary.instance ? secondary : primary),
                interface: (request) => (request.instance === primary.instance ? Effect.succeed({ sequence: 1, elements: [brush] }) : read),
                capture: (request) => Ref.update(requested, Array.append(Struct.pick(request, ['instance', 'source', 'mode']))).pipe(Effect.andThen(request.instance === primary.instance ? Effect.succeed({ frames: [Result.succeed(frame)] }) : capture)),
            },
        });
        const { value, content } = yield* call('view', { of: 'document', id: board, annotations: true });
        assert.sameDeepMembers(
            [...(yield* Ref.get(requested))],
            [
                { instance: primary.instance, source: { _tag: 'windows', numbers: [7] }, mode: { _tag: 'still', text: false, annotations: [{ frame: left, label: '2', window: 7 }] } },
                { instance: secondary.instance, source: { _tag: 'windows', numbers: [9] }, mode: { _tag: 'still', text: false, annotations } },
            ],
        );

        expect(value['captures']).toStrictEqual([
            { instance: primary.instance, frames: [{ ...picture, image: imageId }] },
            { instance: secondary.instance, frames: [second] },
        ]);

        assert.deepStrictEqual<unknown>(value['unreadable'], unreadable);
        assert.deepStrictEqual(pictures(content), pngs);
    }),
);

it.effect('refuses a document absent from all windows before capture', () =>
    Effect.gen(function* () {
        const { call } = yield* open({ running: [primary, secondary] });
        const id = 'file:///synthetic/none.sketch';
        assert.strictEqual((yield* Effect.flip(call('view', { of: 'document', id }))).message, `${id} not open`);
    }),
);

it.effect('counts a pixel in a picture of a document while one watch of its process lasts and its window shows that document, and in no picture taken before the last watch ended', () =>
    withSupervisor(function* (settle) {
        const other = Installation.make({ url: new URL('file:///Applications/Gallery.app/'), identifier: 'test.gallery', name: 'Gallery', activationPolicy: 'regular' });
        const borrowed = Instance.Watched.make({ ...secondary, ...Struct.pick(other, ['identifier', 'name', 'url']) });
        const { call, run } = yield* open({
            running: [primary, borrowed],
            installed: [FakeApplication.installation, other],
            client: { watch: (request) => Effect.succeed(request.instance === borrowed.instance ? borrowed : primary), capture: (request) => Effect.as(settle, { frames: [Result.succeed(request.instance === primary.instance ? frame : otherFrame)] }) },
        });
        yield* run(Target.use(({ find }) => find(FakeApplication.installation.name)));
        yield* settle;
        const { value } = yield* call('view', { of: 'document', id: board });
        yield* settle;
        const captures = yield* decodeImages(value['captures']);
        assert.deepStrictEqual(captures.map(Struct.get('instance')), [primary.instance, borrowed.instance]);
        const [first, second] = captures;
        assertDefined(second);
        const space = first.frames[0].image;
        const retired = second.frames[0].image;
        assert.notStrictEqual(space, retired);
        yield* call('applications', { action: 'open', application: primary.instance });
        const held = yield* run(pixels({ state: primary.state, space }));
        assert.deepStrictEqual(held.value([25, 60]), Result.succeed({ point: [150, 320], windows: [7], window: Option.some(7) }));
        const switched = yield* run(pixels({ state: shows({ ...window, document: 'file:///synthetic/other.sketch' }), space }));
        yield* call('applications', { action: 'open', application: borrowed.instance });
        const released = yield* run(pixels({ state: borrowed.state, space: retired }));
        const failures = [switched, released].map((result) => Result.getOrThrow(Result.flip(result.value([25, 60]))));

        expect(failures).toMatchObject([{ reason: { _tag: 'StaleImage', windows: [7] } }, { reason: { _tag: 'StaleImage', windows: [9] } }]);

        yield* call('view', { of: 9 });
        const fresh = yield* run(pixels({ state: borrowed.state }));
        assert.deepStrictEqual(fresh.value([25, 60]), Result.succeed({ point: [150, 320], windows: [9], window: Option.some(9) }));
    }),
);

// --- [OBJECTS]

it.effect('refuses an object where no renderer draws it', () =>
    Effect.gen(function* () {
        const { view } = yield* viewing();
        assert.strictEqual((yield* Effect.flip(view({ of: 'object', id: 'layer-1' }))).message, 'Sketchbook object layer-1: unsupported (renderer)');
    }),
);

it.effect('shows the object a renderer draws under its title and scaled size', () =>
    Effect.gen(function* () {
        const { view } = yield* viewing({ toolkit: { render }, client: { scale: ({ image }) => Effect.succeed({ png: image.toReversed(), width: 117, height: 43 }) } });
        const { value, content } = yield* view({ of: 'object', id: 'rectangle' });
        assert.deepStrictEqual(value, { object: { title: 'Sketchbook · rectangle', width: 117, height: 43 } });
        assert.deepStrictEqual(
            content.flatMap((block) => (block.type === 'image' ? [[block.data, block.mimeType]] : [])),
            [[Uint8Array.of(71, 78, 80, 137), 'image/png']],
        );
    }),
);
