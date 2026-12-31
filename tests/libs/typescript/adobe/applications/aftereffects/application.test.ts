import { assert } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { AfterEffects } from '@rasm/aftereffects/application';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { afterEffectsContract } from '@rasm/testing-adobe/contracts/after-effects';
import { Effect, Fiber, Option, Struct } from 'effect';
import { vi } from 'vitest';
import { FakeAfterEffects } from '#/fake-after-effects';

// --- [FIXTURES] ------------------------------------------------------------------------

const OUTPUT_FILE = { nativePath: '/plugin/output' };

// --- [TESTS] ---------------------------------------------------------------------------

FakeAfterEffects.suite('AfterEffects', (it) => {
    // --- [CONTAINMENT]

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
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.query], ['Missing', 'layer', foreign.path]);
        }),
    );

    // --- [EXECUTION]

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
            yield* AfterEffects.render(yield* Specifier.parse('/project/item[@id=31]'), OUTPUT_FILE, options);
            assert.deepStrictEqual([comp.frames, other.frames, other.resolutionFactor], [[], [{ ...saved, path: OUTPUT_FILE.nativePath }], [3, 5]]);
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
            const failed = yield* Effect.flip(AfterEffects.render(yield* Specifier.parse('/project/item[0]'), OUTPUT_FILE));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.cause, comp.frames, comp.resolutionFactor], ['Refused', cause, [], [2, 4]]);
        }),
    );

    it.effect(
        'refuses a folder, which has no frame',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(AfterEffects.render(yield* Specifier.parse('/project/item[2]'), OUTPUT_FILE));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Missing', 'CompItem']);
        }),
    );

    // --- [EXPORTS]

    it.effect.each([
        { asked: 'nothing', options: {}, film: { renderSettings: 'Best Settings', outputModule: 'Lossless', timeSpanStart: 0, timeSpanDuration: 9, skipFrames: 0 } },
        {
            asked: 'templates in any case, a second of it and every other frame',
            options: { renderSettings: 'draft settings', outputModule: 'Alpha Only', timeSpanStart: 2, timeSpanDuration: 1, skipFrames: 1 },
            film: { renderSettings: 'Draft Settings', outputModule: 'Alpha Only', timeSpanStart: 2, timeSpanDuration: 1, skipFrames: 1 },
        },
    ])(
        'renders the requested composition alone as $asked asks, and leaves the queue as it was',
        Effect.fnUntraced(function* ({ options, film }) {
            const { renderQueue } = yield* FakeAfterEffects;
            const before = renderQueue.statuses;
            yield* AfterEffects.exportComposition(yield* Specifier.parse('/project/item[@id=31]'), OUTPUT_FILE, options);
            assert.deepStrictEqual([renderQueue.films, renderQueue.statuses], [[{ ...film, composition: 31, file: OUTPUT_FILE.nativePath }], before]);
        }),
    );

    it.effect.each([true, false])(
        'hands the composition alone to Media Encoder, its queue started: %s',
        Effect.fnUntraced(function* (start) {
            const { renderQueue } = yield* FakeAfterEffects;
            const before = renderQueue.statuses;
            yield* AfterEffects.exportComposition(yield* Specifier.parse('/project/item[@id=31]'), OUTPUT_FILE, { queueInAME: { start } });
            assert.deepStrictEqual(
                renderQueue.sent.map((sent) => [sent.start, sent.films.map(Struct.pick(['composition', 'file']))]),
                [[start, [{ composition: 31, file: OUTPUT_FILE.nativePath }]]],
            );
            assert.deepStrictEqual([renderQueue.films, renderQueue.statuses], [[], before]);
        }),
    );

    it.effect.each([
        { end: 'ERR_STOPPED', lastError: 'disk is full', options: {}, reason: 'Refused', cause: 'disk is full' },
        { end: 'USER_STOPPED', lastError: '', options: {}, reason: 'Cancelled', cause: undefined },
        { end: 'DONE', lastError: '', options: { renderSettings: 'Fast' }, reason: 'Missing', cause: undefined },
        { end: 'DONE', lastError: '', options: { outputModule: 'Fast' }, reason: 'Missing', cause: undefined },
    ] as const)(
        'fails as $reason for $options in a queue that ends as $end, and leaves the queue as it was',
        Effect.fnUntraced(function* ({ end, lastError, options, reason, cause }) {
            const { renderQueue } = yield* FakeAfterEffects;
            const before = renderQueue.statuses;
            Object.assign(renderQueue, { end, lastError });
            const failed = yield* Effect.flip(AfterEffects.exportComposition(yield* Specifier.parse('/project/item[@id=31]'), OUTPUT_FILE, options));
            assert.deepStrictEqual([failed.reason._tag, failed.cause], [reason, cause]);
            assert.deepStrictEqual([renderQueue.films, renderQueue.statuses], [[], before]);
        }),
    );

    it.effect(
        'stops the render of an export that is interrupted, and leaves the queue as it was',
        Effect.fnUntraced(function* () {
            const { renderQueue } = yield* FakeAfterEffects;
            const before = renderQueue.statuses;
            Object.assign(renderQueue, { end: 'RENDERING' });
            const exporting = yield* Effect.forkChild(AfterEffects.exportComposition(yield* Specifier.parse('/project/item[@id=31]'), OUTPUT_FILE));
            yield* Effect.repeat(Effect.yieldNow, { until: () => renderQueue.rendering });
            yield* Fiber.interrupt(exporting);
            assert.deepStrictEqual([renderQueue.rendering, renderQueue.films, renderQueue.statuses], [false, [], before]);
        }),
    );

    it.effect(
        'refuses to export while the queue renders, which takes no change then',
        Effect.fnUntraced(function* () {
            const { renderQueue } = yield* FakeAfterEffects;
            Object.assign(renderQueue, { end: 'RENDERING' });
            renderQueue.renderAsync();
            const during = renderQueue.statuses;
            const failed = yield* Effect.flip(AfterEffects.exportComposition(yield* Specifier.parse('/project/item[@id=31]'), OUTPUT_FILE));
            assert.deepStrictEqual([failed.reason._tag, renderQueue.rendering, renderQueue.statuses], ['Unavailable', true, during]);
        }),
    );

    // --- [TOOLS]

    it.effect(
        'selects each tool it lists, by the number After Effects gives it',
        Effect.fnUntraced(function* () {
            const [{ app }, listed] = yield* Effect.all([FakeAfterEffects, AfterEffects.tools]);
            const selected = yield* Effect.forEach(listed, ({ id }) => Effect.map(Effect.andThen(AfterEffects.selectTool(id), AfterEffects.activeTool), (active) => [app.project.toolType, active]));
            assert.deepStrictEqual(selected, [
                [7, { id: 'Tool_Pen', label: 'Tool_Pen' }],
                [13, { id: 'Tool_Arrow', label: 'Tool_Arrow' }],
            ]);
        }),
    );

    it.effect(
        'refuses a tool the application does not declare and keeps the selected one',
        Effect.fnUntraced(function* () {
            const selected = yield* AfterEffects.activeTool;
            const failed = yield* Effect.flip(AfterEffects.selectTool('Tool_Hand'));
            assert.instanceOf(failed, SearchError);
            assert.strictEqual(failed.reason._tag, 'Missing');
            assert.deepStrictEqual(yield* AfterEffects.activeTool, selected);
        }),
    );

    it.effect(
        'reads no tool from a type the application does not declare',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeAfterEffects;
            Object.assign(app.project, { toolType: 8 });
            assert.strictEqual((yield* Effect.flip(AfterEffects.activeTool)).reason._tag, 'Missing');
        }),
    );
});

afterEffectsContract.onFake(FakeAfterEffects.layer, { execute: AfterEffects.execute, state: FakeAfterEffects.useSync(({ comp }) => ({ composition: comp.id, layer: comp.layers[1].id })) });
