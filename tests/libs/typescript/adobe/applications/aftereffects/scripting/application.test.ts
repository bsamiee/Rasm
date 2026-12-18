import { assert, layer } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { AfterEffects } from '@rasm/aftereffects/scripting/application';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { Effect, Option, Struct } from 'effect';
import { FakeAfterEffects, afterEffectsTestLayer } from '#/fake-after-effects';

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(afterEffectsTestLayer, { buildPerTest: true })('AfterEffects', (it) => {
    it.effect(
        'resolves zero-based specifier indexes over the one-based items and layers of a project',
        Effect.fnUntraced(function* () {
            const [{ containment }, { comp, other, folder, footage }] = yield* Effect.all([AfterEffects, FakeAfterEffects]);
            const resolved = yield* Effect.forEach(['/project/item[0]', '/project/item[1]', '/project/item[2]', '/project/item[-1]', '/project/item[0]/layer[0]'], (path) => Effect.flatMap(Specifier.parse(path), containment.resolve));
            assert.deepStrictEqual(resolved, [comp, other, folder, footage, comp.layers[1]]);
        }),
    );

    it.effect(
        'references project items by id and layers by id inside their composition',
        Effect.fnUntraced(function* () {
            const [{ containment }, { comp, folder, footage }] = yield* Effect.all([AfterEffects, FakeAfterEffects]);
            assertSome(Option.all([comp, folder, footage, comp.layers[1]].map((value) => Option.map(containment.reference(value), Struct.get('specifier')))), ['/project/item[@id=17]', '/project/item[@id=99]', '/project/item[@id=98]', '/project/item[@id=17]/layer[@id=25]']);
        }),
    );

    it.effect(
        'finds a layer by id in its own composition alone',
        Effect.fnUntraced(function* () {
            const [{ containment }, { comp }] = yield* Effect.all([AfterEffects, FakeAfterEffects]);
            const [own, foreign] = yield* Effect.all([Specifier.parse('/project/item[@id=17]/layer[@id=25]'), Specifier.parse('/project/item[@id=17]/layer[@id=49]')]);
            assert.strictEqual(yield* containment.resolve(own), comp.layers[1]);
            const failed = yield* Effect.flip(containment.resolve(foreign));
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.query], ['Missing', 'layer', Option.some(foreign.path)]);
        }),
    );

    it.effect(
        'ends dialog suppression, without reporting the hidden alerts, when the suppressed work fails',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeAfterEffects;
            yield* Effect.flip(AfterEffects.suppressDialogs.pipe(Effect.andThen(Effect.fail('failed')), Effect.scoped));
            assert.strictEqual(app.beginSuppressDialogs.mock.calls.length, 1);
            assert.deepStrictEqual(app.endSuppressDialogs.mock.calls, [[false]]);
        }),
    );

    it.effect(
        'closes the undo group of a script that throws, and names the line it threw on',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeAfterEffects;
            const failed = yield* Effect.flip(AfterEffects.execute('(function () {\n    throw new Error("cannot edit");\n})', 'Tint layer'));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason, failed.subject], [{ _tag: 'Thrown', line: Option.some(2) }, 'cannot edit']);
            assert.deepStrictEqual(app.beginUndoGroup.mock.calls, [['Tint layer']]);
            assert.strictEqual(app.endUndoGroup.mock.calls.length, 1);
        }),
    );
});
