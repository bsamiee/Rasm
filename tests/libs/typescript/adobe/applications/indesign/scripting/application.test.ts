import { assert, layer } from '@effect/vitest';
import { InDesign } from '@rasm/indesign/scripting/application';
import { Specifier } from '@rasm/object-model/specifier';
import { Array, Effect, Option } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign, inDesignTestLayer } from '#/fake-indesign';

// --- [TESTS] ---------------------------------------------------------------------------

layer(inDesignTestLayer, { buildPerTest: true })('InDesign', (it) => {
    it.effect(
        'refuses an id path InDesign resolves to an object of another kind',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            Object.assign(app, { doScript: () => FakeInDesign.domObject('Spread', '/document[@id=1]/spread[@id=7]', { spreadHidden: false }) });
            const failed = yield* Effect.flip(InDesign.resolve(yield* Specifier.parse('/document[@id=1]/page[@id=7]')));
            assert.strictEqual(failed._tag, 'SearchError');
            assert.deepStrictEqual(failed.query, Option.some('/document[@id=1]/page[@id=7]'));
        }),
    );

    it.effect(
        'resolves an id path to its object, not a collection of one',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const page = FakeInDesign.domObject('Page', '/document[@id=1]/page[@id=7]', { name: '7' });
            Object.assign(app, { doScript: () => page });
            assert.strictEqual(yield* InDesign.resolve(yield* Specifier.parse('/document[@id=1]/page[@id=7]')), page);
        }),
    );

    it.effect(
        'resolves a collection path InDesign cannot resolve through the collection its parent holds',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const pages = [FakeInDesign.domObject('Page', '/document[@id=1]/page[0]', {}), FakeInDesign.domObject('Page', '/document[@id=1]/page[1]', {})];
            const document = FakeInDesign.domObject('Document', '/document[@id=1]', { createTOC: () => undefined, pages: { everyItem: () => ({ toSpecifier: () => '/document[@id=1]/page', getElements: () => pages }) } });
            Object.assign(app, { doScript: (_script: unknown, _language: unknown, [path]: readonly string[]) => (path === document.toSpecifier() ? document : undefined) });
            assert.deepStrictEqual(yield* InDesign.resolve(yield* Specifier.parse('/document[@id=1]/page')), pages);
        }),
    );

    it.effect(
        'refuses a range InDesign cannot resolve without trying its parent or siblings',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const doScript = vi.fn<() => undefined>();
            Object.assign(app, { doScript });
            const failed = yield* Effect.flip(InDesign.resolve(yield* Specifier.parse('(/document[0]/page[0] to /document[0]/page[1])')));
            assert.include(failed, { _tag: 'SearchError', subject: 'range' });
            assert.strictEqual(doScript.mock.calls.length, 1);
        }),
    );

    it.effect(
        'closes unsaved the documents a failed undo step opened, and only those',
        Effect.fnUntraced(function* () {
            const [{ app }, { SaveOptions }] = yield* Effect.all([FakeInDesign, InDesign]);
            const close = vi.fn<(id: number, saving: unknown) => void>();
            const everyItem = vi
                .fn<() => { readonly id: readonly number[] }>()
                .mockReturnValueOnce({ id: [4, 11] })
                .mockReturnValue({ id: [4, 11, 16, 23] });
            Object.assign(app, { documents: { everyItem, itemByID: (id: number) => ({ close: (saving: unknown) => close(id, saving) }) } });
            assert.strictEqual(yield* Effect.flip(InDesign.commit('Change layout', Effect.fail('refused'))), 'refused');
            assert.deepStrictEqual(close.mock.calls, [
                [16, SaveOptions.NO],
                [23, SaveOptions.NO],
            ]);
        }),
    );

    it.effect(
        'replaces a stale listener of the same name once, and adds one listener per target and event however often it listens',
        Effect.fnUntraced(function* () {
            const host = yield* InDesign;
            const remove = vi.fn<() => void>();
            const add = vi.fn<(type: string, listener: unknown, captures: boolean, options: { readonly name: string }) => void>();
            const document = Option.liftPredicate(FakeInDesign.domObject('Document', '/document[@id=7]', { createTOC: () => undefined, eventListeners: { itemByName: () => ({ isValid: true, remove }), add } }), InDesign.document).pipe(Option.getOrThrow);
            yield* Effect.forEach(['afterOpen', 'afterOpen', 'afterClose'] as const, (type) => host.listen(document, type, 'proof'), { discard: true });
            assert.strictEqual(remove.mock.calls.length, 2);
            assert.deepStrictEqual(
                Array.map(add.mock.calls, (call) => [call[0], call[3].name]),
                [
                    ['afterOpen', 'proof:afterOpen'],
                    ['afterClose', 'proof:afterClose'],
                ],
            );
        }),
    );
});
