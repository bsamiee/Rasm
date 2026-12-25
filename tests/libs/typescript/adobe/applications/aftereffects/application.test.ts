import { assert } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { AfterEffects } from '@rasm/aftereffects/application';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { Effect, Option, Struct } from 'effect';
import { vi } from 'vitest';
import { FakeAfterEffects } from '#/fake-after-effects';

// --- [FIXTURES] ------------------------------------------------------------------------

const WRITTEN = { nativePath: '/plugin/frame.png' };

// --- [TESTS] ---------------------------------------------------------------------------

FakeAfterEffects.suite('AfterEffects', (it) => {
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

    // --- [RENDERS]

    it.effect.each([
        { asked: 'nothing', options: {}, saved: { time: 13.25, resolution: [1, 1] } },
        { asked: 'a time and a downsampling', options: { time: 2.5, resolutionFactor: [2, 2] }, saved: { time: 2.5, resolution: [2, 2] } },
    ] as const)(
        'saves only the requested composition as $asked asks, and restores its preview',
        Effect.fnUntraced(function* ({ options, saved }) {
            const { comp, other } = yield* FakeAfterEffects;
            yield* AfterEffects.render(yield* Specifier.parse('/project/item[@id=31]'), WRITTEN, options);
            assert.deepStrictEqual([comp.frames, other.frames, other.resolutionFactor], [[], [{ ...saved, path: WRITTEN.nativePath }], [3, 5]]);
        }),
    );

    it.effect.each([
        { stage: 'starting the save', save: (fail: () => never) => fail() },
        { stage: 'waiting for the save', save: (fail: () => never) => ({ wait: fail }) },
    ])(
        'restores the preview resolution when $stage fails',
        Effect.fnUntraced(function* ({ save }) {
            const { comp } = yield* FakeAfterEffects;
            const cause = new Error('disk is full');
            vi.spyOn(comp, 'saveFrameToPng').mockImplementation(
                save.bind(undefined, () => {
                    throw cause;
                }),
            );
            const failed = yield* Effect.flip(AfterEffects.render(yield* Specifier.parse('/project/item[0]'), WRITTEN));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.cause, comp.frames, comp.resolutionFactor], ['Refused', cause, [], [2, 4]]);
        }),
    );

    it.effect(
        'refuses a folder, which has no frame',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(AfterEffects.render(yield* Specifier.parse('/project/item[2]'), WRITTEN));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Missing', 'CompItem']);
        }),
    );

    // --- [TOOLS]

    it.effect(
        'reads the tool it selected',
        Effect.fnUntraced(function* () {
            yield* AfterEffects.toolbar.select('Tool_Arrow');
            assert.strictEqual((yield* AfterEffects.toolbar.current).id, 'Tool_Arrow');
        }),
    );

    it.effect(
        'refuses a tool the application does not declare and keeps the selected one',
        Effect.fnUntraced(function* () {
            const selected = yield* AfterEffects.toolbar.current;
            const failed = yield* Effect.flip(AfterEffects.toolbar.select('Tool_Hand'));
            assert.instanceOf(failed, SearchError);
            assert.strictEqual(failed.reason._tag, 'Missing');
            assert.deepStrictEqual(yield* AfterEffects.toolbar.current, selected);
        }),
    );

    it.effect(
        'reads no tool from a type the application does not declare',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeAfterEffects;
            Object.assign(app.project, { toolType: 8 });
            assert.strictEqual((yield* Effect.flip(AfterEffects.toolbar.current)).reason._tag, 'Missing');
        }),
    );
});
