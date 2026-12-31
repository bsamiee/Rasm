import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertUndefined } from '@effect/vitest/utils';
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

type Viewing = Effect.Success<ReturnType<typeof viewing>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCaptures = Schema.decodeUnknownEffect(Schema.Struct({ captures: Schema.NonEmptyArray(Schema.Struct({ instance: Schema.optionalKey(Schema.String), frames: Schema.NonEmptyArray(Schema.Struct({ image: Schema.optionalKey(Schema.String), width: Schema.Int, height: Schema.Int })) })) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, frame, instance, open, target, window, withSupervisor } = FakeApplication;
const panel = { ...window, number: 5, kind: 'panel' as const };
const prompt = { ...window, number: 9, prompting: true, kind: 'dialog' as const };
const shows = (...windows: readonly (typeof window)[]) => Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows });
const showing = (...windows: readonly (typeof window)[]) => Instance.Watched.make(Struct.assign(instance, { state: shows(...windows) }));
const viewing = Effect.fnUntraced(function* ({ client, ...options }: NonNullable<Parameters<typeof open>[0]> = {}) {
    const requests = yield* Ref.make<readonly Pick<Capture, 'source' | 'mode'>[]>([]);
    const application = yield* open({
        ...options,
        client: {
            capture: ({ source, mode }) =>
                Ref.update(requests, Array.append({ source, mode })).pipe(
                    Effect.as({ frames: [Result.succeed(Capture.Image.make({ ...frame, ...(source._tag === 'region' && { frame: source.frame, width: 60, height: 40, windows: [source.window ?? window.number] }), ...(source._tag === 'windows' && { windows: [...source.numbers] }) }))] }),
                ),
            ...client,
        },
    });
    return {
        ...application,
        target: application.call('applications', { action: 'open', application: instance.instance }),
        view: (parameters: Parameters<typeof application.call>[1] = {}) => Effect.flatMap(application.call('view', parameters), ({ value }) => decodeCaptures(value)),
        sources: Effect.map(Ref.get(requests), Array.map(Struct.get('source'))),
        modes: Effect.map(Ref.get(requests), Array.map(Struct.get('mode'))),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PIXELS]

it.effect('places a pixel of a shown window on the screen, its far corner only where the caller includes edges', () =>
    Effect.gen(function* () {
        const { run, target: choose, view } = yield* viewing();
        yield* choose;
        yield* view();
        const { value } = yield* run(target((selected) => selected.screenPointOf({ state: instance.state, container: undefined })));
        assert.deepStrictEqual(value([25, 60]), Result.succeed({ point: [150, 320], windows: [7], window: Option.some(7) }));
        assert.deepStrictEqual(value([120, 80], Number.isLessThanOrEqualTo), Result.succeed({ point: [340, 360], windows: [7], window: Option.some(7) }));
        const beyond = yield* Effect.forEach([[120, 0] as const, [0, 80] as const, [-1, 10] as const], (pixel) => value(pixel).pipe(Effect.fromResult, Effect.flip));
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
        const { run, list, target: choose, view } = yield* viewing({ client: { watch: () => Effect.succeed(watched) } });
        yield* list([watched]);
        yield* choose;
        yield* view({ of: 7 });
        yield* view(second);
        const unnamed = yield* run(target((selected) => selected.screenPointOf({ state: watched.state, container: undefined })));
        const refusal = yield* unnamed.value([25, 60]).pipe(Effect.fromResult, Effect.flip);
        assertInstanceOf(refusal, McpSchema.InvalidParams);
        assert.strictEqual(refusal.message, 'in required among images of windows 7 and 8');
        const secondWindow = yield* run(target((selected) => selected.screenPointOf({ state: watched.state, container: 8 })));
        assert.deepStrictEqual(secondWindow.value([25, 30]), Result.succeed({ point: [...point], windows: [8], window: Option.some(8) }));
    }),
);

it.effect('counts a pixel in the last whole window after a rectangle of it was shown, and in the rectangle where its image is named', () =>
    Effect.gen(function* () {
        const { run, sources, target: choose, view } = yield* viewing();
        yield* choose;
        yield* view();
        const [{ frames }] = (yield* view({ of: [60, 40, 60, 40] })).captures;
        assert.deepStrictEqual((yield* sources)[1], {
            _tag: 'region',
            window: window.number,
            frame: [
                [220, 280],
                [120, 80],
            ],
        });
        const whole = yield* run(target((selected) => selected.screenPointOf({ state: instance.state, container: undefined })));
        assert.deepStrictEqual(Result.getOrThrow(whole.value([25, 60])).point, [150, 320]);
        const rectangle = yield* run(target((selected) => selected.screenPointOf({ state: instance.state, container: undefined, space: frames[0].image })));
        assert.deepStrictEqual(Result.getOrThrow(rectangle.value([25, 10])).point, [270, 300]);
    }),
);

it.effect('counts a pixel in the newest of the rectangles shown of a window no image shows whole', () =>
    Effect.gen(function* () {
        const { run, target: choose, view } = yield* viewing();
        yield* choose;
        yield* view({ of: [100, 200, 60, 40], space: 'screen' });
        yield* view({ of: [220, 280, 120, 80], space: 'screen' });
        const { value } = yield* run(target((selected) => selected.screenPointOf({ state: instance.state, container: undefined })));
        assert.deepStrictEqual(Result.getOrThrow(value([25, 10])).point, [270, 300]);
    }),
);

it.effect.each([
    { change: 'moved', state: shows({ ...window, frame: [[101, 200], window.frame[1]] }) },
    { change: 'closed', state: shows() },
])('refuses a pixel of a window $change since its image was shown', ({ state }) =>
    Effect.gen(function* () {
        const { run, target: choose, view } = yield* viewing();
        yield* choose;
        yield* view();
        const { value } = yield* run(target((selected) => selected.screenPointOf({ state, container: undefined })));
        const error = yield* value([25, 60]).pipe(Effect.fromResult, Effect.flip);
        assertInstanceOf(error, AutomationToolsError);
        assert.deepStrictEqual(error.reason, { _tag: 'StaleImage', windows: [7] });
    }),
);

it.effect.each([
    { change: 'its process left the list', happen: ({ list }: Viewing) => list([]) },
    { change: 'the list could not be read', happen: ({ refuse }: Viewing) => refuse(AutomationError.of({ _tag: 'notOnConsole' }, 'instances')) },
    { change: 'its window moved', happen: ({ list }: Viewing) => list([showing({ ...window, frame: [[101, 200], window.frame[1]] })]) },
])('shows a picture but takes no pixel of it where, during its capture, $change', ({ happen }) =>
    Effect.gen(function* () {
        const during = yield* Ref.make(Effect.void);
        const application = yield* viewing({ client: { capture: () => Effect.as(Effect.flatten(Ref.get(during)), { frames: [Result.succeed(frame)] }) } });
        const { call, list, target: choose } = application;
        yield* choose;
        const shown = Effect.gen(function* () {
            const { value, content } = yield* call('view');
            const [{ frames }] = (yield* decodeCaptures(value)).captures;
            return [content.filter(({ type }) => type === 'image').length, frames[0].image !== undefined];
        });
        yield* Ref.set(during, happen(application));
        assert.deepStrictEqual(yield* shown, [1, false]);
        yield* Ref.set(during, Effect.void);
        yield* list([instance]);
        assert.deepStrictEqual(yield* Effect.andThen(choose, shown), [1, true]);
    }),
);

// --- [CAPTURES]

it.effect.each([
    { parameters: {}, annotations: [], text: false },
    { parameters: { text: true }, annotations: [], text: true },
    {
        parameters: { annotations: true },
        annotations: [
            { frame: window.frame, label: '2', window: 7 },
            { frame: window.frame, label: '6', window: 12 },
            { frame: window.frame, label: '4', window: 8 },
            { frame: window.frame, label: '9' },
        ],
        text: false,
    },
])('captures annotations, each with the window that shows it, and text only where $parameters asks for them', ({ parameters, annotations, text }) =>
    Effect.gen(function* () {
        const { frame: area } = window;
        const elements = [
            container(1, 'main', { title: 'Canvas', window: 7, children: [control(2, 'brush', { text: 'Brush', frame: area }), container(5, 'menu', { title: 'File', kind: 'menu', window: 12, children: [control(6, 'new', { text: 'New', frame: area })] })] }),
            container(3, 'copy', { title: 'Canvas copy', window: 8, children: [control(4, 'pen', { text: 'Pen', frame: area })] }),
            container(8, 'status', { title: 'Status', kind: 'statusItem', children: [control(9, 'item', { text: 'Item', frame: area })] }),
        ];
        const { target: choose, view, modes } = yield* viewing({ read: (scope) => Effect.succeed({ sequence: 11, elements: scope._tag === 'application' ? elements : [] }) });
        yield* choose;
        const { captures } = yield* view(parameters);
        assert.deepStrictEqual(yield* modes, [{ _tag: 'still', annotations, text }]);
        assert.deepStrictEqual(
            captures.map(({ instance: id, frames }) => [id, frames.map(({ width, height }) => [width, height])]),
            [[instance.instance, [[120, 80]]]],
        );
    }),
);

it.effect('shows the windows it could capture beside the failure of another, and takes pixels of those alone', () =>
    Effect.gen(function* () {
        const copy: typeof window = { ...window, number: 9, container: 2, frame: [[400, 200], window.frame[1]] };
        const watched = showing(window, copy);
        const frames = [Result.fail(AutomationError.of({ _tag: 'noBackingStore' }, 'window 7')), Result.succeed({ ...frame, frame: copy.frame, windows: [copy.number] })];
        const { call, list, run, target: choose } = yield* viewing({ client: { watch: () => Effect.succeed(watched), capture: () => Effect.succeed({ frames }) } });
        yield* list([watched]);
        yield* choose;
        const { value, content } = yield* call('view', { of: 'all' });
        const [capture] = yield* Schema.decodeUnknownEffect(Schema.NonEmptyArray(Schema.Struct({ frames: Schema.Array(Schema.JsonObject) })))(value['captures']);
        assert.deepStrictEqual([capture.frames.map((each) => '$error' in each), content.filter(({ type }) => type === 'image').length], [[true, false], 1]);
        const { value: toScreen } = yield* run(target((selected) => selected.screenPointOf({ state: watched.state, container: undefined })));
        assert.deepStrictEqual(toScreen([25, 60]), Result.succeed({ point: [450, 320], windows: [9], window: Option.some(9) }));
    }),
);

it.effect('keeps the picture of an opener whose menu gives no answer, and names that failure beside it', () =>
    Effect.gen(function* () {
        const main = container(1, 'main', { title: 'Canvas', window: window.number, children: [control(2, 'file', { text: 'File', opens: 5 })] });
        const { call, target: choose } = yield* viewing({ read: (scope) => (scope._tag === 'menu' ? AutomationError.of({ _tag: 'unanswered' }, 'menu') : Effect.succeed({ sequence: 1, elements: [main] })) });
        yield* choose;
        const { value, content } = yield* call('view', { of: 2 });
        assert.strictEqual(content.filter(({ type }) => type === 'image').length, 1);
        assert.deepStrictEqual<unknown>(value['unreadable'], [{ _tag: 'AutomationError', reason: 'unanswered', values: [], message: 'menu unanswered' }]);
    }),
);

it.effect('views a window number or a container it read without reading the interface again', () =>
    Effect.gen(function* () {
        const reads = yield* Ref.make(0);
        const main = container(1, 'main', { title: 'Canvas', window: window.number, children: [] });
        const { target: choose, view, sources } = yield* viewing({ read: (scope) => Ref.update(reads, Number.increment).pipe(Effect.as({ sequence: 1, elements: scope._tag === 'application' ? [main] : [] })) });
        yield* choose;
        yield* Ref.set(reads, 0);
        yield* view({ of: window.number });
        yield* view({ of: 1 });
        assert.strictEqual(yield* Ref.get(reads), 0);
        assert.deepStrictEqual(yield* sources, [
            { _tag: 'windows', numbers: [7] },
            { _tag: 'windows', numbers: [7] },
        ]);
    }),
);

it.effect('reports the seconds recorded to a client that asks for progress, until the recording ends', () =>
    withSupervisor(function* (settle) {
        const { client, target: choose } = yield* viewing({ client: { capture: ({ mode }) => Effect.as(Effect.sleep(mode._tag === 'recording' ? mode.duration : 0), { frames: [Result.succeed(frame)] }) } });
        const { handle } = yield* choose;
        const recording = yield* Effect.forkChild(client.callTool({ name: 'view', arguments: { handle, duration: 2500 }, _meta: { progressToken: 'clip' } }));
        yield* settle;
        yield* TestClock.adjust('1 second');
        yield* TestClock.adjust('1 second');
        yield* settle;
        assertUndefined(recording.pollUnsafe());
        yield* TestClock.adjust('500 millis');
        yield* Fiber.join(recording);
        assert.deepStrictEqual<unknown>(
            Array.map(yield* Queue.clear(client.notifications), Struct.get('payload')),
            [0, 1, 2].map((progress) => ({ progressToken: 'clip', progress, total: 2.5, message: `recorded ${progress} of 2.5 s` })),
        );
    }),
);

it.effect.each([{ duration: 200 }, { text: true }, { annotations: true }])('refuses %j of the whole screen, which no target is held for', (parameters) =>
    Effect.gen(function* () {
        const { call } = yield* open();
        const { message } = yield* Effect.flip(call('view', { of: 'all', ...parameters }));
        assert.strictEqual(message, 'of:"all" without a target takes no annotations, duration or text');
    }),
);

it.effect('shows the whole screen for all without a target, and only the presented windows of a target held', () =>
    Effect.gen(function* () {
        const { list, sources, target: choose, view } = yield* viewing({ client: { screen: () => Effect.succeed({ frames: [Result.succeed(frame)] }) } });
        const { captures } = yield* view({ of: 'all' });
        assert.deepStrictEqual([captures.map(({ instance: owner }) => owner), yield* sources], [[undefined], []]);
        yield* list([showing(window, { ...window, number: 8, presented: false }, { ...window, number: 9 })]);
        yield* choose;
        yield* view({ of: 'all' });
        assert.deepStrictEqual(yield* sources, [{ _tag: 'windows', numbers: [7, 9] }]);
    }),
);

it.effect.each([
    { case: 'a prompt above the window', stack: [panel, prompt, window], numbers: [9, 12] },
    { case: 'a window above the prompt', stack: [panel, window, prompt], numbers: [7, 12] },
    { case: 'panels alone', stack: [panel], numbers: [5, 12] },
] as const)('shows as front the frontmost window or prompt past the panels above it, with the open menus, for $case', ({ stack, numbers }) =>
    Effect.gen(function* () {
        const { list, sources, target: choose, view } = yield* viewing();
        yield* list([showing(...stack, { ...window, number: 12, kind: 'menu' })]);
        yield* choose;
        yield* view({ of: 'front' });
        assert.deepStrictEqual(yield* sources, [{ _tag: 'windows', numbers }]);
    }),
);

it.effect.each([
    { content: 'windows out of sight', state: shows({ ...window, presented: false, minimized: true }, { ...window, number: 8, presented: false }), refusal: 'Sketchbook not open window 7 minimized, window 8 not presented' },
    { content: 'a status item alone', state: Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, windows: [], statusItems: Result.succeed(1) }), refusal: 'Sketchbook not open no window, a status item inspect lists' },
])('refuses front of a target that has $content, naming what it has', ({ state, refusal }) =>
    Effect.gen(function* () {
        const { call, list, target: choose } = yield* viewing();
        yield* list([Instance.Watched.make(Struct.assign(instance, { state }))]);
        yield* choose;
        assert.strictEqual((yield* Effect.flip(call('view', { of: 'front' }))).message, refusal);
    }),
);

it.effect('keeps the windows of a document when another process fails to capture it, and refuses a document none has', () =>
    Effect.gen(function* () {
        const id = 'file:///synthetic/board.sketch';
        const first = showing({ ...window, document: id }, { ...window, number: 8, document: 'file:///synthetic/other.sketch' });
        const second = Instance.Watched.make({ ...showing({ ...window, number: 9, document: id }), instance: Instance.fields.instance.make('321@654') });
        const { call } = yield* open({
            running: [first, second],
            client: { capture: (request) => (request.instance === second.instance ? AutomationError.of({ _tag: 'noBackingStore' }, 'window 9') : Effect.succeed({ frames: [Result.succeed({ ...frame, windows: request.source._tag === 'windows' ? request.source.numbers : [] })] })) },
        });
        const { value, content } = yield* call('view', { of: 'document', id });
        const result = yield* Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ instance: Schema.String, frames: Schema.NonEmptyArray(Schema.JsonObject) })))(value['captures']);
        assert.deepStrictEqual(
            result.map(({ instance: owner, frames: [image] }) => [owner, image['windows'], image['$error']]),
            [
                [first.instance, [7], undefined],
                [second.instance, undefined, { _tag: 'AutomationError', reason: 'noBackingStore', values: [], message: 'window 9 no backing store' }],
            ],
        );
        assert.strictEqual(content.filter(({ type }) => type === 'image').length, 1);
        assert.strictEqual((yield* Effect.flip(call('view', { of: 'document', id: 'file:///synthetic/none.sketch' }))).message, 'file:///synthetic/none.sketch not open');
    }),
);

it.effect('labels each window of a document with the controls of its own process, though no target is held', () =>
    Effect.gen(function* () {
        const id = 'file:///synthetic/board.sketch';
        const first = showing({ ...window, document: id });
        const second = Instance.Watched.make({ ...showing({ ...window, number: 9, document: id }), instance: Instance.fields.instance.make('321@654') });
        const trees = new Map([
            [
                first.instance,
                container(1, 'left', {
                    title: 'Board',
                    window: 7,
                    children: [
                        control(2, 'brush', {
                            text: 'Brush',
                            frame: [
                                [110, 210],
                                [40, 20],
                            ],
                        }),
                    ],
                }),
            ],
            [
                second.instance,
                container(1, 'right', {
                    title: 'Board',
                    window: 9,
                    children: [
                        control(3, 'pen', {
                            text: 'Pen',
                            frame: [
                                [290, 210],
                                [40, 20],
                            ],
                        }),
                    ],
                }),
            ],
        ]);
        const requested = yield* Ref.make<readonly (readonly [string, unknown])[]>([]);
        const { call } = yield* open({
            running: [first, second],
            client: {
                watch: ({ instance: owner }) => Effect.succeed(owner === second.instance ? second : first),
                interface: ({ instance: owner }) => Effect.succeed({ sequence: 1, elements: Array.fromNullishOr(trees.get(owner)) }),
                capture: ({ instance: owner, mode }) => Ref.update(requested, Array.append([owner, mode._tag === 'still' && mode.annotations] as const)).pipe(Effect.as({ frames: [Result.succeed({ ...frame, windows: [owner === second.instance ? 9 : 7] })] })),
            },
        });
        yield* call('view', { of: 'document', id, annotations: true });
        assert.deepStrictEqual(
            new Map(yield* Ref.get(requested)),
            new Map<string, unknown>([
                [
                    first.instance,
                    [
                        {
                            frame: [
                                [110, 210],
                                [40, 20],
                            ],
                            label: '2',
                            window: 7,
                        },
                    ],
                ],
                [
                    second.instance,
                    [
                        {
                            frame: [
                                [290, 210],
                                [40, 20],
                            ],
                            label: '3',
                            window: 9,
                        },
                    ],
                ],
            ]),
        );
    }),
);

it.effect('counts a pixel in a picture of a document while one watch of its process lasts and its window shows that document, and in no picture taken before the last watch ended', () =>
    withSupervisor(function* (settle) {
        const id = 'file:///synthetic/board.sketch';
        const attached = showing({ ...window, document: id });
        const other = Installation.make({ url: new URL('file:///Applications/Gallery.app/'), identifier: 'test.gallery', name: 'Gallery', activationPolicy: 'regular' });
        const borrowed = Instance.Watched.make(Struct.assign(attached, { instance: Instance.fields.instance.make('321@654'), identifier: other.identifier, name: other.name, url: other.url, state: shows({ ...window, number: 9, document: id }) }));
        const { call, run } = yield* viewing({
            running: [attached, borrowed],
            installed: [FakeApplication.installation, other],
            client: { watch: ({ instance: owner }) => Effect.succeed(owner === borrowed.instance ? borrowed : attached), capture: ({ source }) => Effect.as(settle, { frames: [Result.succeed({ ...frame, windows: source._tag === 'windows' ? source.numbers : [] })] }) },
        });
        yield* run(Target.use(({ find }) => find(FakeApplication.installation.name)));
        yield* settle;
        const { captures } = yield* Effect.flatMap(call('view', { of: 'document', id }), ({ value }) => decodeCaptures(value));
        yield* settle;
        const images = new Map(captures.map(({ instance: owner, frames: [{ image }] }) => [owner, image] as const));
        const reasonOf = Effect.fnUntraced(function* (owner: typeof attached, state: Instance['state'] = owner.state) {
            yield* call('applications', { action: 'open', application: owner.instance });
            const { value } = yield* run(Effect.scoped(Effect.flatMap(Target.use(Struct.get('current')), (selected) => selected.screenPointOf({ state, space: images.get(owner.instance) }))));
            return Result.match(value([25, 60]), { onSuccess: ({ point }) => point, onFailure: (failure) => ('reason' in failure ? failure.reason._tag : failure._tag) });
        });
        const switched = shows({ ...window, document: 'file:///synthetic/other.sketch' });
        assert.deepStrictEqual<unknown>([yield* reasonOf(attached), yield* reasonOf(attached, switched), yield* reasonOf(borrowed)], [[150, 320], 'StaleImage', 'StaleImage']);
    }),
);

// --- [OBJECTS]

it.effect('refuses an object where no renderer draws it', () =>
    Effect.gen(function* () {
        const { call, target: choose } = yield* viewing();
        yield* choose;
        assert.strictEqual((yield* Effect.flip(call('view', { of: 'object', id: 'layer-1' }))).message, 'Sketchbook object layer-1: unsupported (renderer)');
    }),
);

it.effect('shows the object a renderer draws under its title and scaled size', () =>
    Effect.gen(function* () {
        const { call, target: choose } = yield* viewing({ toolkit: { render: ({ application: { name } }, id) => Effect.succeed({ image: Uint8Array.of(137, 80, 78, 71), title: `${name} · ${id}` }) }, client: { scale: ({ image }) => Effect.succeed({ png: image.toReversed(), width: 117, height: 43 }) } });
        yield* choose;
        const { value, content } = yield* call('view', { of: 'object', id: 'rectangle' });
        assert.deepStrictEqual(value, { object: { title: 'Sketchbook · rectangle', width: 117, height: 43 } });
        assert.deepStrictEqual(
            content.flatMap((block) => (block.type === 'image' ? [[block.data, block.mimeType]] : [])),
            [[Uint8Array.of(71, 78, 80, 137), 'image/png']],
        );
    }),
);
