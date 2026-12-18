import { assert, describe, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Photoshop } from '@rasm/photoshop/scripting/application';
import { Cause, Deferred, Effect, Exit, Fiber, Option, Schema } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/fake-application';

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock<unknown>(import('adobe:photoshop'), async () => {
    const loaded = await import('#/fake-application');
    return loaded.Host.module;
});

describe('descriptor play', () => {
    it.effect('reports the command whose reply is an Action Manager error, not the first command', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const refusal = { _obj: 'error', result: -25_920, message: 'Operation unavailable' };
            host.action.batchPlay.mockResolvedValue([{ value: 7 }, refusal]);
            const error = yield* Effect.flip(Photoshop.play([{ _obj: 'get' }, { _obj: 'delete' }]));
            assert.instanceOf(error, ObjectModelError);
            assert.deepStrictEqual([error.reason._tag, error.subject], ['Refused', 'delete']);
        }),
    );

    it.effect('reads every property against the target document and merges replies', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.action.batchPlay.mockResolvedValue([{ title: 'Proof' }, { count: 23 }]);
            const facts = yield* Photoshop.property(Schema.Struct({ title: Schema.String, count: Schema.Int }), 'document');
            assert.deepStrictEqual(facts, { title: 'Proof', count: 23 });
            assert.deepStrictEqual(host.action.batchPlay.mock.calls, [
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
});

describe('modal execution and document history', () => {
    it.effect.each([
        { number: 2, reason: 'Cancelled' },
        { number: 17, reason: 'Refused' },
    ])('maps modal rejection $number to $reason without running the body', ({ number, reason }) =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const ran = yield* Deferred.make<void>();
            host.core.executeAsModal.mockRejectedValue({ number });
            const failure = yield* Effect.flip(Photoshop.modal('Reorder layers', () => Deferred.succeed(ran, undefined)));
            assert.deepStrictEqual([failure.reason._tag, failure.subject, failure.number, yield* Deferred.isDone(ran)], [reason, 'Reorder layers', Option.some(number), false]);
        }),
    );

    it.effect('host onCancel interrupts an in-flight body and releases its resources', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const started = yield* Deferred.make<void>();
            const released = yield* Deferred.make<void>();
            const running = yield* Photoshop.modal('Draw path', () => Deferred.succeed(started, undefined).pipe(Effect.andThen(Effect.never), Effect.ensuring(Deferred.succeed(released, undefined)))).pipe(Effect.forkScoped);
            yield* Deferred.await(started);
            const cancel = yield* Deferred.await(host.cancelled);
            cancel();
            const exit = yield* Fiber.await(running);
            assert.isTrue(Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause));
            yield* Deferred.await(released);
        }),
    );

    it.effect.each([
        { commit: true, outcome: Effect.succeed('complete'), expected: Exit.succeed('complete') },
        { commit: false, outcome: Effect.fail('rollback'), expected: Exit.fail('rollback') },
    ])('resumes only still-valid documents with commit=$commit', ({ commit, outcome, expected }) =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            host.app.documents.push(new Host.Document(82));
            host.action.validateReference.mockImplementation((reference) => Schema.is(Schema.Struct({ _ref: Schema.Literal('document'), _id: Schema.Literal(41) }))(reference));
            const exit = yield* Effect.exit(Photoshop.modal('Change image', (context) => Photoshop.history('Change image', context, outcome)));
            assert.deepStrictEqual(exit, expected);
            assert.sameDeepMembers(host.context.hostControl.suspendHistory.mock.calls, [[{ documentID: 41, name: 'Change image' }], [{ documentID: 82, name: 'Change image' }]]);
            assert.sameDeepMembers(host.action.validateReference.mock.calls, [[{ _ref: 'document', _id: 41 }], [{ _ref: 'document', _id: 82 }]]);
            assert.deepStrictEqual(host.context.hostControl.resumeHistory.mock.calls, [[{ historySuspensionID: 1041 }, commit]]);
        }),
    );
});

describe('object containment', () => {
    it.effect('finds a nested layer by document-relative ID and generates its canonical reference', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const group = new Host.Layer(10, host.doc);
            const child = new Host.Layer(95, host.doc, group);
            group.layers = [child];
            host.doc.layers = [group];
            const { containment } = yield* Photoshop;
            assert.strictEqual(yield* containment.resolve(yield* Host.requested('/document[@id=41]/layer[@id=95]')), child);
            assert.deepStrictEqual(containment.reference(child), Option.some({ type: 'Layer', specifier: '/document[@id=41]/layer[@id=95]', name: Option.none(), valid: true }));
        }).pipe(Effect.provideServiceEffect(Photoshop, Photoshop.make)),
    );

    it.effect('finds count items by collection index and generates a document reference through their parent collection', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const collection = Object.assign(new Array<unknown>(), { parent: host.doc });
            const item = { typename: 'CountItem', parent: collection, name: 'Marker' };
            collection.push(item);
            Object.assign(host.doc, { countItems: collection });
            const { containment } = yield* Photoshop;
            assert.strictEqual(yield* containment.resolve(yield* Host.requested('/document[@id=41]/countItem[0]')), item);
            assert.deepStrictEqual(containment.reference(item), Option.some({ type: 'CountItem', specifier: '/document[@id=41]/countItem[0]', name: Option.some('Marker'), valid: true }));
        }).pipe(Effect.provideServiceEffect(Photoshop, Photoshop.make)),
    );

    it.effect('resolves fonts by their PostScript name rather than the display name or list position', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const font = { typename: 'TextFont', name: 'Source Serif', postScriptName: 'SourceSerif4-Regular' };
            const fonts = [{ typename: 'TextFont', name: 'Source Serif', postScriptName: 'SourceSerif4-Bold' }, font];
            Object.assign(host.app, { fonts: Object.assign(fonts, { getByName: (name: string) => fonts.find(({ postScriptName }) => postScriptName === name) }) });
            const { containment } = yield* Photoshop;
            assert.strictEqual(yield* containment.resolve(yield* Host.requested('/textFont[@postScriptName="SourceSerif4-Regular"]')), font);
            assert.deepStrictEqual(containment.reference(font), Option.some({ type: 'TextFont', specifier: '/textFont[@postScriptName="SourceSerif4-Regular"]', name: Option.some('Source Serif'), valid: true }));
        }).pipe(Effect.provideServiceEffect(Photoshop, Photoshop.make)),
    );
});
