import { assert, layer } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { Photoshop } from '@rasm/photoshop/application';
import { fakeHostObject } from '@rasm/testing-adobe/fake-host-object';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import type { File } from 'adobe:uxp';
import { Cause, Deferred, Effect, Exit, Fiber, Layer, Option, Queue, Schema, Stream } from 'effect';
import { vi } from 'vitest';
import { FakePhotoshop } from '#/fake-photoshop';

// --- [FIXTURES] ------------------------------------------------------------------------

const WRITTEN = fakeHostObject<File>({ isEntry: true, url: 'file:///plugin/temp/proof.png', nativePath: '/plugin/temp/proof.png' });

const nest = ({ app }: FakePhotoshop['Service'], document: InstanceType<FakePhotoshop['Service']['app']['Document']>) => {
    const group = new app.Layer(12, document);
    const inner = new app.Layer(27, document, group);
    const target = new app.Layer(63, document, inner);
    const sibling = new app.Layer(71, document, inner);
    const uncle = new app.Layer(88, document, group);
    const outside = new app.Layer(97, document);
    Object.assign(target, { bounds: { left: 13, top: 21, right: 89, bottom: 134 } });
    Object.assign(group, { layers: [inner, uncle] });
    Object.assign(inner, { layers: [target, sibling] });
    Object.assign(document, { layers: [group, outside] });
    return [group, inner, target, sibling, uncle, outside] as const;
};

// --- [TESTS] ---------------------------------------------------------------------------

FakePhotoshop.suite('Photoshop', (it) => {
    it.effect(
        'refuses a batch under the command whose reply is an Action Manager error, not the first command',
        Effect.fnUntraced(function* () {
            const { action } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ value: 7 }, { _obj: 'error', result: -25_920, message: 'Operation unavailable' }]);
            const failed = yield* Effect.flip(Photoshop.play([{ _obj: 'get' }, { _obj: 'delete' }]));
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

    it.effect.each([
        { number: 2, reason: 'Cancelled' },
        { number: 9, reason: 'Unavailable' },
        { number: 17, reason: 'Refused' },
    ])(
        'fails a modal scope Photoshop rejects with error $number as $reason without running its body',
        Effect.fnUntraced(function* ({ number, reason }) {
            const { core } = yield* FakePhotoshop;
            const ran = yield* Deferred.make<void>();
            core.executeAsModal.mockRejectedValue({ number });
            const failed = yield* Effect.flip(Photoshop.modal('Reorder layers', () => Deferred.succeed(ran, undefined)));
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.number, yield* Deferred.isDone(ran)], [reason, 'Reorder layers', Option.some(number), false]);
        }),
    );

    it.effect(
        'interrupts a running modal body when Photoshop cancels it, and releases what the body held',
        Effect.fnUntraced(function* () {
            const { context } = yield* FakePhotoshop;
            const [started, released] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            const running = yield* Photoshop.modal('Draw path', () => Deferred.succeed(started, undefined).pipe(Effect.andThen(Effect.never), Effect.ensuring(Deferred.succeed(released, undefined)))).pipe(Effect.forkScoped);
            yield* Deferred.await(started);
            context.onCancel();
            const exit = yield* Fiber.await(running);
            assert.isTrue(Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause));
            assert.isTrue(yield* Deferred.isDone(released));
        }),
    );

    it.effect.each([
        { commit: true, outcome: Exit.succeed('complete') },
        { commit: false, outcome: Exit.fail('rollback') },
    ])(
        'suspends history on every document and resumes it with commit=$commit on the documents still open',
        Effect.fnUntraced(function* ({ commit, outcome }) {
            const { app, action, context } = yield* FakePhotoshop;
            app.documents.push(new app.Document(82));
            action.validateReference.mockImplementation(Schema.is(Schema.Struct({ _ref: Schema.Literal('document'), _id: Schema.Literal(41) })));
            assert.deepStrictEqual(yield* Effect.exit(Photoshop.modal('Change image', (held) => Photoshop.history('Change image', held, outcome))), outcome);
            assert.sameDeepMembers(context.hostControl.suspendHistory.mock.calls, [[{ documentID: 41, name: 'Change image' }], [{ documentID: 82, name: 'Change image' }]]);
            assert.deepStrictEqual(context.hostControl.resumeHistory.mock.calls, [[{ historySuspensionID: 1041 }, commit]]);
        }),
    );

    it.effect(
        'resolves a nested layer by its document id and references it under its document',
        Effect.fnUntraced(function* () {
            const { app, document } = yield* FakePhotoshop;
            const { containment } = yield* Photoshop;
            const group = new app.Layer(10, document);
            const child = new app.Layer(95, document, group);
            group.layers = [child];
            document.layers = [group];
            assert.strictEqual(yield* containment.resolve(yield* Specifier.parse('/document[@id=41]/layer[@id=95]')), child);
            assert.deepStrictEqual(containment.reference(child), Option.some({ type: 'Layer', specifier: '/document[@id=41]/layer[@id=95]', name: Option.none(), valid: true }));
        }),
    );

    it.effect(
        'resolves a count item by index and references it through the document owning its collection',
        Effect.fnUntraced(function* () {
            const { document } = yield* FakePhotoshop;
            const { containment } = yield* Photoshop;
            const countItems = Object.assign(new Array<unknown>(), { parent: document });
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

    it.effect(
        'reads the named properties of every layer in one call, leaving out what a layer lacks',
        Effect.fnUntraced(function* () {
            const { action } = yield* FakePhotoshop;
            action.batchPlay.mockResolvedValue([{ list: [{ layerID: 12, name: 'Ink' }, { layerID: 27 }] }]);
            assert.deepStrictEqual(yield* Photoshop.multiGet(Schema.Struct({ layerID: Schema.Int, name: Schema.optionalKey(Schema.String) }), 'layer', { _ref: 'document', _id: 41 }), [{ layerID: 12, name: 'Ink' }, { layerID: 27 }]);
            assert.deepStrictEqual(action.batchPlay.mock.lastCall?.[0], [{ _obj: 'multiGet', _target: { _ref: 'document', _id: 41 }, extendedReference: [['layerID', 'name'], { _obj: 'layer', index: 1, count: -1 }], options: { failOnMissingProperty: false, failOnMissingElement: false } }]);
        }),
    );

    // --- [RENDERS]

    it.effect.each([
        { target: '/document[@id=41]', source: { documentID: 41 } },
        { target: '/document[@id=41]/layer[@id=63]', source: { documentID: 41, layerID: 63 } },
    ])(
        'reads the pixels of $target scaled as asked, and releases the image data Photoshop holds',
        Effect.fnUntraced(function* ({ target, source }) {
            const photoshop = yield* FakePhotoshop;
            nest(photoshop, photoshop.document);
            const dispose = vi.fn<() => void>();
            const data = new Uint8Array([9, 8, 7]);
            const bounds = { left: 0, top: 0, right: 1, bottom: 1 };
            photoshop.imaging.getPixels.mockResolvedValue({ imageData: { width: 1, height: 1, components: 3, colorProfile: 'sRGB', getData: () => Promise.resolve(data), dispose }, sourceBounds: bounds, level: 2 });
            assert.deepStrictEqual(yield* Photoshop.pixels(yield* Specifier.parse(target), { targetSize: { height: 1 } }), { data, width: 1, height: 1, components: 3, colorProfile: 'sRGB', bounds, level: 2 });
            assert.deepStrictEqual(photoshop.imaging.getPixels.mock.calls, [[{ targetSize: { height: 1 }, ...source }]]);
            assert.strictEqual(dispose.mock.calls.length, 1);
        }),
    );

    it.effect.each([
        { target: '/document[@id=41]', visible: [true, true, true, true, true, true], crop: [] },
        { target: '/document[@id=41]/layer[@id=63]', visible: [true, true, true, false, false, false], crop: [[{ left: 13, top: 21, right: 89, bottom: 134 }]] },
    ])(
        'crops and isolates a nested layer in a PNG duplicate for $target, or keeps the whole document',
        Effect.fnUntraced(function* ({ target, visible, crop }) {
            const photoshop = yield* FakePhotoshop;
            const source = nest(photoshop, photoshop.document);
            const duplicate = new photoshop.app.Document(209);
            const copied = nest(photoshop, duplicate);
            photoshop.document.duplicate.mockResolvedValue(duplicate);
            yield* Photoshop.render(yield* Specifier.parse(target), WRITTEN, { compression: 9 });
            assert.deepStrictEqual(
                copied.map((item) => item.visible),
                visible,
            );
            assert.isTrue(source.every((item) => item.visible));
            assert.deepStrictEqual<readonly unknown[]>(duplicate.crop.mock.calls, crop);
            assert.deepStrictEqual(duplicate.saveAs.png.mock.calls, [[WRITTEN, { compression: 9 }, true]]);
            assert.deepStrictEqual(photoshop.context.hostControl.registerAutoCloseDocument.mock.calls, [[duplicate.id]]);
            assert.isEmpty(photoshop.document.saveAs.png.mock.calls);
        }),
    );

    it.effect(
        'closes the duplicate unsaved and saves nothing when Photoshop refuses to close it with the modal scope',
        Effect.fnUntraced(function* () {
            const photoshop = yield* FakePhotoshop;
            const duplicate = new photoshop.app.Document(209);
            photoshop.document.duplicate.mockResolvedValue(duplicate);
            photoshop.context.hostControl.registerAutoCloseDocument.mockRejectedValue(new Error('no modal ownership'));
            const failed = yield* Effect.flip(Photoshop.render(yield* Specifier.parse('/document[@id=41]'), WRITTEN));
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
            assert.strictEqual(duplicate.closeWithoutSaving.mock.calls.length, 1);
            assert.isEmpty(duplicate.saveAs.png.mock.calls);
            assert.isEmpty(photoshop.document.closeWithoutSaving.mock.calls);
        }),
    );
});

layer(Layer.merge(FakePhotoshop.host, fakeUxpHost), { buildPerTest: true })('Photoshop notifications', (it) => {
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
                const { notifications, operations } = yield* Photoshop;
                const observed = yield* Queue.unbounded<readonly string[]>();
                yield* notifications.pipe(
                    Stream.runForEach(() => Effect.flatMap(operations, (held) => Queue.offer(observed, held.toSorted()))),
                    Effect.forkScoped({ startImmediately: true }),
                );
                yield* ready;
                yield* Effect.forEach(
                    [
                        { event: 'modalStateChanged', descriptor: { level: 1, title: 'Transform' }, held: ['Transform'] },
                        { event: 'toolModalStateChanged', descriptor: { level: 2, kind: { _enum: 'tool', _value: 'Paint' }, title: 'Ignored' }, held: ['Paint', 'Transform'] },
                        { event: 'modalStateChanged', descriptor: { level: 'invalid', title: 'Malformed' }, held: ['Paint', 'Transform'] },
                        { event: 'modalStateChanged', descriptor: { level: 0, title: 'Transform' }, held: ['Paint'] },
                        { event: 'toolModalStateChanged', descriptor: { level: 0, kind: { _enum: 'tool', _value: 'Paint' } }, held: [] },
                    ],
                    Effect.fnUntraced(function* ({ event, descriptor, held }) {
                        emit(event, descriptor);
                        assert.deepStrictEqual(yield* Queue.take(observed), held);
                    }),
                );
            }).pipe(Effect.provideServiceEffect(Photoshop, Photoshop.make), Effect.scoped);
        }),
    );
});
