import { assert, layer } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { Photoshop } from '@rasm/photoshop/scripting/application';
import { Cause, Deferred, Effect, Exit, Fiber, Option, Schema } from 'effect';
import { FakePhotoshop, photoshopTestLayer } from '#/fake-photoshop';

// --- [TESTS] ---------------------------------------------------------------------------

layer(photoshopTestLayer, { buildPerTest: true })('Photoshop', (it) => {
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
            assert.deepStrictEqual(yield* Photoshop.property(Schema.Struct({ title: Schema.String, count: Schema.Int }), 'document'), { title: 'Proof', count: 23 });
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
});
