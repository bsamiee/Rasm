import { assert, layer } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { Specifier } from '@rasm/object-model/specifier';
import { Photoshop } from '@rasm/photoshop/application';
import { photoshopContract } from '@rasm/testing-adobe/contracts/photoshop';
import { fakeHostObject } from '@rasm/testing-adobe/fake-host-object';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import type { File } from 'adobe:uxp';
import { Array, Deferred, Effect, Exit, Fiber, Layer, Option, Queue, Ref, Schema, Stream } from 'effect';
import { Assert } from 'effect/testing';
import { FakePhotoshop } from '#/fake-photoshop';

// --- [FIXTURES] ------------------------------------------------------------------------

const OUTPUT_FILE = fakeHostObject<File>({ isEntry: true, url: 'file:///plugin/temp/proof.png', nativePath: '/plugin/temp/proof.png' });

const nestLayers = ({ app, document }: FakePhotoshop['Service']) => {
    const outside = new app.Layer(97, document);
    const group = new app.Layer(12, document);
    const uncle = new app.Layer(88, document, group);
    const inner = new app.Layer(27, document, group);
    const target = Object.assign(new app.Layer(63, document, inner), { bounds: { left: 13, top: 21, right: 89, bottom: 134 } });
    return { group, inner, outside, target, uncle, sibling: new app.Layer(71, document, inner) };
};

// --- [TESTS] ---------------------------------------------------------------------------

FakePhotoshop.suite('Photoshop', (it) => {
    // --- [DESCRIPTORS]

    it.effect(
        'refuses a batch under the command whose reply is an Action Manager error, not the first command',
        Effect.fnUntraced(function* () {
            const { action } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ value: 7 }, { _obj: 'error', result: -25_920, message: 'Operation unavailable' }]);
            const failed = yield* Effect.flip(Photoshop.batchPlay([{ _obj: 'get' }, { _obj: 'delete' }]));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Refused', 'delete']);
        }),
    );

    it.effect(
        'gets each property of the target document in one batch and merges the replies',
        Effect.fnUntraced(function* () {
            const { action } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ title: 'Proof' }, { count: 23 }]);
            assert.deepStrictEqual(yield* Photoshop.readProperties(Schema.Struct({ title: Schema.String, count: Schema.Int }), 'document'), { title: 'Proof', count: 23 });
            assert.deepStrictEqual(action.batchPlay.mock.calls, [
                [
                    [
                        { _obj: 'get', _target: [{ _property: 'title' }, { _ref: 'document', _enum: 'ordinal', _value: 'targetEnum' }] },
                        { _obj: 'get', _target: [{ _property: 'count' }, { _ref: 'document', _enum: 'ordinal', _value: 'targetEnum' }] },
                    ],
                    {},
                ],
            ]);
        }),
    );

    it.effect(
        'reads the named properties of every layer in one call, a background layer among them where the document has one',
        Effect.fnUntraced(function* () {
            const { action, add, app, document } = yield* FakePhotoshop;
            const photograph = add(82);
            [document, photograph].forEach((each) => {
                Reflect.construct(app.Layer, [27, each]);
            });
            const names = Schema.Struct({ layerID: Schema.Int, name: Schema.String });
            const read = (_id: number) => Photoshop.multiGet(names, 'layer', { _ref: 'document', _id });
            assert.deepStrictEqual(
                [yield* read(41), yield* read(82)],
                [
                    [{ layerID: 27, name: 'Layer 27' }],
                    [
                        { layerID: 1, name: 'Layer 1' },
                        { layerID: 27, name: 'Layer 27' },
                    ],
                ],
            );
            assert.strictEqual(action.batchPlay.mock.calls.length, 2);
        }),
    );

    // --- [EXECUTION]

    it.effect.each([
        { openEdit: undefined, ended: [] },
        { openEdit: 'commit', ended: [[true]] },
        { openEdit: 'cancel', ended: [[false]] },
    ] as const)(
        'enters a modal scope with the open edit of a person ended by $openEdit',
        Effect.fnUntraced(function* ({ openEdit, ended }) {
            const { core } = yield* FakePhotoshop;
            const calls = yield* Photoshop.executeAsModal('Crop', () => Effect.sync(() => [...core.endModalToolState.mock.calls]), { ...(openEdit !== undefined && { openEdit }), timeOut: 7 });
            assert.deepStrictEqual<readonly unknown[]>(calls, ended);
            assert.deepStrictEqual(core.executeAsModal.mock.lastCall?.[1], { commandName: 'Crop', timeOut: 7 });
        }),
    );

    it.effect.each([
        { number: 2, reason: 'Cancelled' },
        { number: 9, reason: 'Unavailable' },
        { number: 17, reason: 'Refused' },
    ])(
        'fails a modal scope Photoshop rejects with error $number as $reason without running its body',
        Effect.fnUntraced(function* ({ number, reason }) {
            const { core } = yield* FakePhotoshop;
            const bodyRun = yield* Deferred.make<void>();
            core.executeAsModal.mockRejectedValue({ number });
            const failed = yield* Effect.flip(Photoshop.executeAsModal('Reorder layers', () => Deferred.succeed(bodyRun, undefined)));
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.number, yield* Deferred.isDone(bodyRun)], [reason, 'Reorder layers', Option.some(number), false]);
        }),
    );

    it.effect.each([
        { outcome: Exit.succeed('complete'), states: ['Change image'] },
        { outcome: Exit.fail('rollback'), states: [] },
    ])(
        'leaves $states in the history of each document still open after a change ends as $outcome',
        Effect.fnUntraced(function* ({ outcome, states }) {
            const { add, close, document } = yield* FakePhotoshop;
            const second = add(82);
            const closed = add(93);
            const change = Effect.andThen(
                Effect.sync(() => close(closed)),
                outcome,
            );
            assert.deepStrictEqual(yield* Effect.exit(Photoshop.commit('Change image', change)), outcome);
            assert.deepStrictEqual(
                [document, second].map(({ historyStates }) => historyStates.map(({ name }) => name)),
                [states, states],
            );
        }),
    );

    it.effect(
        'ends a change the user cancels as cancelled, once its body has let go of what it held, and keeps no edit of it',
        Effect.fnUntraced(function* () {
            const { cancel, document } = yield* FakePhotoshop;
            const [started, released] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            const release = Effect.andThen(
                Effect.promise(() => Promise.resolve()),
                Deferred.succeed(released, undefined),
            );
            const running = yield* Photoshop.commit('Draw path', Deferred.succeed(started, undefined).pipe(Effect.andThen(Effect.never), Effect.ensuring(release))).pipe(Effect.flip, Effect.forkScoped);
            yield* Deferred.await(started);
            cancel();
            const failed = yield* Fiber.join(running);
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, yield* Deferred.isDone(released), document.historyStates], ['Cancelled', 'Draw path', true, []]);
        }),
    );

    it.effect(
        'returns an interrupted caller only after its body has let go of what it held',
        Effect.fnUntraced(function* () {
            const { document } = yield* FakePhotoshop;
            const [started, releasing, released, returned] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>(), Deferred.make<void>(), Deferred.make<void>()]);
            const release = Effect.andThen(Deferred.succeed(releasing, undefined), Deferred.await(released));
            const running = yield* Photoshop.commit('Draw path', Deferred.succeed(started, undefined).pipe(Effect.andThen(Effect.never), Effect.ensuring(release))).pipe(Effect.forkScoped);
            yield* Deferred.await(started);
            const interrupting = yield* Fiber.interrupt(running).pipe(Effect.andThen(Deferred.succeed(returned, undefined)), Effect.forkScoped);
            yield* Deferred.await(releasing);
            yield* Effect.repeat(Effect.yieldNow, { times: 50 });
            assert.isFalse(yield* Deferred.isDone(returned));
            yield* Deferred.succeed(released, undefined);
            yield* Fiber.join(interrupting);
            Assert.hasInterruptsOnly(yield* Fiber.await(running));
            assert.isEmpty(document.historyStates);
        }),
    );

    it.effect(
        'plays a recorded step with the settings it holds, and records what each run ended with',
        Effect.fnUntraced(function* () {
            const { action } = yield* FakePhotoshop;
            const applied = yield* Ref.make<readonly number[]>([]);
            const Trim = Schema.Struct({ margin: Schema.FiniteFromString });
            const trim = Photoshop.recordable({ name: 'Trim', method: 'playTrim', info: Trim, run: ({ margin }) => Effect.as(Ref.update(applied, Array.append(margin)), { margin: Math.min(margin, 50) }) });
            yield* Effect.gen(function* () {
                const { playTrim } = yield* Schema.decodeUnknownEffect(HostObject({ playTrim: HostObject.Callable }))(globalThis);
                const play = (recorded: unknown) => Effect.tryPromise({ try: () => Promise.resolve(playTrim({}, recorded)), catch: ObjectModelError.refused('playTrim') });
                yield* trim.run({ margin: 80 });
                assert.deepStrictEqual(action.recordAction.mock.calls, [[{ name: 'Trim', methodName: 'playTrim' }, { margin: '50' }]]);
                assert.deepStrictEqual(yield* play({ margin: '12' }), { margin: '12' });
                const { cause } = yield* play({ margin: 'wide' }).pipe(Effect.asVoid, Effect.flip);
                assert.instanceOf(cause, Schema.SchemaError);
            }).pipe(Effect.provide(trim.layer));
            assert.deepStrictEqual([yield* Ref.get(applied), Reflect.get(globalThis, 'playTrim'), action.recordAction.mock.calls.length], [[80, 12], undefined, 1]);
        }),
    );

    // --- [CONTAINMENT]

    it.effect(
        'resolves a nested layer by its id under its document or a group holding it, and refuses it under another document or group',
        Effect.fnUntraced(function* () {
            const photoshop = yield* FakePhotoshop;
            const { containment } = yield* Photoshop;
            const { target } = nestLayers(photoshop);
            photoshop.add(82);
            const find = (path: string) => Effect.flatMap(Specifier.parse(path), containment.resolve);
            assert.deepStrictEqual([yield* find('/document[@id=41]/layer[@id=63]'), yield* find('/document[@id=41]/layer[@id=12]/layer[@id=63]')], [target, target]);
            const failures = yield* Effect.forEach(['/document[@id=82]/layer[@id=63]', '/document[@id=41]/layer[@id=97]/layer[@id=63]', '/document[@id=41]/layer[@id=63]/layer[@id=63]'], (path) => Effect.flip(find(path)));
            assert.deepStrictEqual(
                failures.map(({ _tag }) => _tag),
                ['SearchError', 'SearchError', 'SearchError'],
            );
            assert.deepStrictEqual(containment.reference(target), Option.some({ type: 'Layer', specifier: '/document[@id=41]/layer[@id=63]', name: Option.some('Layer 63'), valid: true }));
        }),
    );

    it.effect(
        'addresses each channel by a specifier that finds it again, two of one name by their place',
        Effect.fnUntraced(function* () {
            const { document } = yield* FakePhotoshop;
            const { containment } = yield* Photoshop;
            const first = Object.assign(document.channels.add(), { name: 'Mask' });
            const second = Object.assign(document.channels.add(), { name: 'Mask' });
            const single = document.channels.add();
            const references = [first, second, single].flatMap((channel) => Option.toArray(containment.reference(channel)).map(({ specifier }) => specifier));
            assert.deepStrictEqual(references, ['/document[@id=41]/alphaChannel[3]', '/document[@id=41]/alphaChannel[4]', '/document[@id=41]/alphaChannel[@name="Alpha 3"]']);
            const objects = yield* Effect.forEach(references, (path) => Effect.flatMap(Specifier.parse(path), containment.resolve));
            assert.isTrue(objects.every((channel, index) => channel === [first, second, single][index]));
        }),
    );

    it.effect(
        'resolves a count item by index and references it through the document owning its collection',
        Effect.fnUntraced(function* () {
            const { document } = yield* FakePhotoshop;
            const { containment } = yield* Photoshop;
            const countItems = Object.assign(Array.empty<unknown>(), { parent: document });
            const marker = { typename: 'CountItem', parent: countItems, name: 'Marker' };
            countItems.push(marker);
            Object.assign(document, { countItems });
            assert.strictEqual(yield* containment.resolve(yield* Specifier.parse('/document[@id=41]/countItem[0]')), marker);
            assert.deepStrictEqual(containment.reference(marker), Option.some({ type: 'CountItem', specifier: '/document[@id=41]/countItem[0]', name: Option.some('Marker'), valid: true }));
        }),
    );

    it.effect(
        'resolves a font by its PostScript name, not its display name or list position',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakePhotoshop;
            const { containment } = yield* Photoshop;
            const regular = { typename: 'TextFont', name: 'Source Serif', postScriptName: 'SourceSerif4-Regular' };
            const fonts = [{ typename: 'TextFont', name: 'Source Serif', postScriptName: 'SourceSerif4-Bold' }, regular];
            Object.assign(app, { fonts: Object.assign(fonts, { getByName: (name: string) => fonts.find(({ postScriptName }) => postScriptName === name) }) });
            assert.strictEqual(yield* containment.resolve(yield* Specifier.parse('/textFont[@postScriptName="SourceSerif4-Regular"]')), regular);
            assert.deepStrictEqual(containment.reference(regular), Option.some({ type: 'TextFont', specifier: '/textFont[@postScriptName="SourceSerif4-Regular"]', name: Option.some('Source Serif'), valid: true }));
        }),
    );

    // --- [IMAGES]

    it.effect.each([
        { target: '/document[@id=41]', size: [32, 24, 3], alpha: 'RGB' },
        { target: '/document[@id=41]/layer[@id=63]', size: [32, 24, 4], alpha: 'RGBA' },
    ])(
        'reads the pixels of $target scaled as asked and in the layout asked, and releases the image Photoshop holds',
        Effect.fnUntraced(function* ({ target, size: [width = 0, height = 0, components = 0], alpha }) {
            const photoshop = yield* FakePhotoshop;
            nestLayers(photoshop);
            const specifier = yield* Specifier.parse(target);
            const { data, ...image } = yield* Photoshop.getPixels(specifier, { targetSize: { height: 24 } });
            assert.deepStrictEqual(image, { width, height, components, pixelFormat: alpha, colorProfile: 'sRGB', bounds: { left: 0, top: 0, right: 64, bottom: 48 }, level: 1 });
            const planar = yield* Photoshop.getPixels(specifier, { chunky: false });
            assert.deepStrictEqual([data.length, data[0], planar.data[0]], [width * height * components, 8, 1]);
            assert.strictEqual(photoshop.images.size, 0);
        }),
    );

    it.effect(
        'encodes a layer with alpha as JPEG bytes at the size asked, and releases the image when Photoshop refuses to encode it',
        Effect.fnUntraced(function* () {
            const photoshop = yield* FakePhotoshop;
            nestLayers(photoshop);
            const target = yield* Specifier.parse('/document[@id=41]/layer[@id=63]');
            assert.deepStrictEqual(yield* Photoshop.encodeImageData(target, { targetSize: { height: 24 } }), new Uint8Array([0xff, 0xd8, 32, 24]));
            photoshop.imaging.encodeImageData.mockRejectedValueOnce(new Error('unsupported profile'));
            const failed = yield* Effect.flip(Photoshop.encodeImageData(target));
            assert.deepStrictEqual([failed._tag, photoshop.images.size], ['ObjectModelError', 0]);
        }),
    );

    it.effect.each([
        { target: '/document[@id=41]', visibleLayers: [97, 12, 27, 63, 71], size: [64, 48] },
        { target: '/document[@id=41]/layer[@id=63]', visibleLayers: [12, 27, 63], size: [76, 113] },
        { target: '/document[@id=41]/layer[@id=27]', visibleLayers: [12, 27, 63, 71], size: [9, 14] },
        { target: '/document[@id=41]/layer[@id=88]', visibleLayers: [12, 88], size: [9, 14] },
    ])(
        'draws $target on a copy showing the layers $shown at $size, closes the copy, and leaves the document as it was',
        Effect.fnUntraced(function* ({ target, visibleLayers, size }) {
            const photoshop = yield* FakePhotoshop;
            const { document, openDocuments } = photoshop;
            const { uncle } = nestLayers(photoshop);
            uncle.visible = false;
            const before = document.lineage.map(({ visible }) => visible);
            const picture = yield* Deferred.make<readonly unknown[]>();
            photoshop.onSave((copy, options, asCopy) => {
                const visible = copy.lineage.filter((each) => each.shown).map(({ id }) => id);
                Deferred.doneUnsafe(picture, Effect.succeed([visible, [copy.width, copy.height], options, asCopy]));
            });
            yield* Photoshop.render(yield* Specifier.parse(target), OUTPUT_FILE, { compression: 9 });
            assert.deepStrictEqual(yield* Deferred.await(picture), [visibleLayers, size, { compression: 9 }, true]);
            assert.deepStrictEqual(
                document.lineage.map(({ visible }) => visible),
                before,
            );
            assert.deepStrictEqual([...openDocuments.keys()], [41]);
        }),
    );

    it.effect(
        'closes the copy unsaved when the user cancels in the middle, or when Photoshop refuses to close it with the scope',
        Effect.fnUntraced(function* () {
            const { cancel, openDocuments, hostControl, onSave } = yield* FakePhotoshop;
            const saved = yield* Deferred.make<void>();
            onSave(() => {
                Deferred.doneUnsafe(saved, Effect.void);
                cancel();
            });
            const document = yield* Specifier.parse('/document[@id=41]');
            hostControl.registerAutoCloseDocument.mockRejectedValueOnce(new Error('no modal ownership'));
            const renderFailure = yield* Effect.flip(Photoshop.render(document, OUTPUT_FILE));
            assert.deepStrictEqual([renderFailure.reason._tag, [...openDocuments.keys()], yield* Deferred.isDone(saved)], ['Refused', [41], false]);
            const cancelled = yield* Effect.flip(Photoshop.render(document, OUTPUT_FILE));
            assert.deepStrictEqual([cancelled.reason._tag, [...openDocuments.keys()], yield* Deferred.isDone(saved)], ['Cancelled', [41], true]);
        }),
    );
});

layer(fakeUxpHost.application(FakePhotoshop, Layer.empty), { buildPerTest: true })('Photoshop notifications', (it) => {
    it.effect(
        'forwards open, save and close with their document, drops select and unknown events, and stops listening when its scope closes',
        Effect.fnUntraced(function* () {
            const { ready, emit, listeners } = yield* FakePhotoshop;
            const collected = yield* Effect.gen(function* () {
                const events = yield* Photoshop.events.pipe(Stream.take(3), Stream.runCollect, Effect.forkScoped({ startImmediately: true }));
                yield* ready;
                emit('open', { documentID: 23 });
                emit('select', { documentID: 89 });
                emit('unknown', { documentID: 19 });
                emit('save', { documentID: 'invalid' });
                emit('close', { documentID: 41 });
                return yield* Fiber.join(events);
            }).pipe(Effect.provideServiceEffect(Photoshop, Photoshop.make), Effect.scoped);
            assert.deepStrictEqual(collected, [
                { name: 'open', target: Option.some('/document[@id=23]'), detail: Option.none() },
                { name: 'save', target: Option.none(), detail: Option.none() },
                { name: 'close', target: Option.some('/document[@id=41]'), detail: Option.none() },
            ]);
            assert.strictEqual(listeners.size, 0);
        }),
    );

    it.effect(
        'holds each modal and tool modal operation until its level returns to zero, ignoring a malformed level',
        Effect.fnUntraced(function* () {
            const { ready, emit } = yield* FakePhotoshop;
            yield* Effect.gen(function* () {
                const { notifications, modalOperations } = yield* Photoshop;
                const observed = yield* Queue.unbounded<readonly string[]>();
                yield* notifications.pipe(
                    Stream.runForEach(() => Effect.flatMap(modalOperations, (operations) => Queue.offer(observed, operations.toSorted()))),
                    Effect.forkScoped({ startImmediately: true }),
                );
                yield* ready;
                yield* Effect.forEach(
                    [
                        { event: 'modalStateChanged', descriptor: { level: 1, title: 'Transform' }, operations: ['Transform'] },
                        { event: 'toolModalStateChanged', descriptor: { level: 2, kind: { _enum: 'tool', _value: 'Paint' }, title: 'Ignored' }, operations: ['Paint', 'Transform'] },
                        { event: 'modalStateChanged', descriptor: { level: 'invalid', title: 'Malformed' }, operations: ['Paint', 'Transform'] },
                        { event: 'modalStateChanged', descriptor: { level: 0, title: 'Transform' }, operations: ['Paint'] },
                        { event: 'toolModalStateChanged', descriptor: { level: 0 }, operations: [] },
                    ],
                    Effect.fnUntraced(function* ({ event, descriptor, operations }) {
                        emit(event, descriptor);
                        assert.deepStrictEqual(yield* Queue.take(observed), operations);
                    }),
                );
            }).pipe(Effect.provideServiceEffect(Photoshop, Photoshop.make), Effect.scoped);
        }),
    );
});

photoshopContract.onFake(FakePhotoshop.layer, {
    execute: Photoshop.execute,
    state: FakePhotoshop.useSync(({ add, app }) => {
        const document = add(52);
        const group = new app.Layer(12, document);
        return { background: document.backgroundLayer?.id ?? 0, document: document.id, group: group.id, layer: new app.Layer(27, document, group).id };
    }),
});
