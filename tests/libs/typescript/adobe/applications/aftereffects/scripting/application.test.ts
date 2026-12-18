import { assert, it } from '@effect/vitest';
import { AfterEffects } from '@rasm/aftereffects/scripting/application';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Effect, Option } from 'effect';
import { Host } from '#/fake-application';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('translates zero-based specifier indexes to one-based AE items and layers', () => {
    const { comp, other, folder, footage, run } = Host.hosted();
    return Effect.gen(function* () {
        const { containment } = yield* AfterEffects;
        const results = yield* Effect.forEach(['/project/item[0]', '/project/item[1]', '/project/item[2]', '/project/item[-1]', '/project/item[0]/layer[0]'], (path) => containment.resolve(Host.requested(path)));
        assert.deepStrictEqual(results, [comp, other, folder, footage, comp.layers[1]]);
    }).pipe(run);
});

it.effect('references each project item class and its composition-relative layers', () => {
    const { comp, folder, footage, run } = Host.hosted();
    return Effect.gen(function* () {
        const { containment } = yield* AfterEffects;
        assert.deepStrictEqual(
            [comp, folder, footage, comp.layers[1]].map((value) => Option.map(containment.reference(value), (ref) => ref.specifier)),
            [Option.some('/project/item[@id=17]'), Option.some('/project/item[@id=99]'), Option.some('/project/item[@id=98]'), Option.some('/project/item[@id=17]/layer[@id=25]')],
        );
    }).pipe(run);
});

it.effect('a global layer lookup cannot escape its owning composition', () => {
    const { comp, run } = Host.hosted();
    return Effect.gen(function* () {
        const { containment } = yield* AfterEffects;
        const [own, other] = yield* Effect.all([containment.resolve(Host.requested('/project/item[@id=17]/layer[@id=25]')), Effect.flip(containment.resolve(Host.requested('/project/item[@id=17]/layer[@id=49]')))]);
        assert.strictEqual(own, comp.layers[1]);
        assert.deepStrictEqual([other.reason._tag, other.subject, other.query], ['Missing', 'layer', Option.some('/project/item[@id=17]/layer[@id=49]')]);
    }).pipe(run);
});

it.effect('restores dialog suppression on failing scoped work', () => {
    const { app, run } = Host.hosted();
    return Effect.gen(function* () {
        yield* Effect.flip(AfterEffects.suppressDialogs.pipe(Effect.andThen(Effect.fail('failed')), Effect.scoped));
        assert.deepStrictEqual(app.beginSuppressDialogs.mock.calls, [[]]);
        assert.deepStrictEqual(app.endSuppressDialogs.mock.calls, [[false]]);
    }).pipe(run);
});

it.effect('closes an undo group even when script evaluation throws in the body', () => {
    const { app, run } = Host.hosted();
    return Effect.gen(function* () {
        const failed = yield* Effect.flip(AfterEffects.execute('(function () {\n    throw new Error("cannot edit");\n})', 'Tint layer'));
        assert.instanceOf(failed, ObjectModelError);
        assert.deepStrictEqual([failed.reason, failed.subject], [{ _tag: 'Thrown', line: Option.some(2) }, 'cannot edit']);
        assert.deepStrictEqual(app.beginUndoGroup.mock.calls, [['Tint layer']]);
        assert.deepStrictEqual(app.endUndoGroup.mock.calls, [[]]);
    }).pipe(run);
});
