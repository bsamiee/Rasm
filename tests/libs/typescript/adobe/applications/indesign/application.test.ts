import { readFileSync, writeFileSync } from 'node:fs';
import { layer } from '@effect/platform-node/NodeServices';
import { assert } from '@effect/vitest';
import { InDesign } from '@rasm/indesign/application';
import { Specifier } from '@rasm/object-model/specifier';
import { fakeHostObject } from '@rasm/testing-adobe/fake-host-object';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpHost } from '@rasm/uxp/host';
import { Array, Deferred, Effect, Fiber, Option, Path, Stream } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';
import { FakeInDesign } from '#/fake-indesign';

// --- [FIXTURES] ------------------------------------------------------------------------

const FILES = UxpHost.of({ uxp: fakeHostObject<UxpHost['Service']['uxp']>({}), fs: fakeHostObject<UxpHost['Service']['fs']>({ readFileSync }) });

// --- [TESTS] ---------------------------------------------------------------------------

FakeInDesign.suite('InDesign', (it) => {
    it.effect(
        'refuses an id path InDesign resolves to an object of another kind',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            Object.assign(app, { doScript: () => FakeInDesign.domObject('Spread', '/document[@id=1]/spread[@id=7]', { spreadHidden: false }) });
            const failed = yield* Effect.flip(InDesign.resolve(yield* Specifier.parse('/document[@id=1]/page[@id=7]')));
            assert.strictEqual(failed._tag, 'SearchError');
            assert.deepStrictEqual(failed.query, '/document[@id=1]/page[@id=7]');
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
            assert.deepStrictEqual(yield* InDesign.resolveAll(yield* Specifier.parse('/document[@id=1]/page')), pages);
        }),
    );

    it.effect(
        'refuses one object for a path naming two, and lists both',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            Object.assign(app, { doScript: () => [FakeInDesign.domObject('Page', '/document[@id=1]/page[@id=7]', {}), FakeInDesign.domObject('Page', '/document[@id=1]/page[@id=9]', {})] });
            const failed = yield* Effect.flip(InDesign.resolve(yield* Specifier.parse('/document[@id=1]/page')));
            assert.deepStrictEqual([failed.reason._tag, failed.candidates], ['Ambiguous', ['/document[@id=1]/page[@id=7]', '/document[@id=1]/page[@id=9]']]);
        }),
    );

    it.effect(
        'selects a tool by its member name, and refuses a name InDesign has no tool for',
        Effect.fnUntraced(function* () {
            const [{ app }, { UITools }] = yield* Effect.all([FakeInDesign, InDesign]);
            const toolBoxTools = { currentTool: UITools.SELECTION_TOOL };
            Object.assign(app, { toolBoxTools });
            assert.strictEqual((yield* Effect.flip(InDesign.selectTool('LASSO_TOOL')))._tag, 'SearchError');
            assert.isTrue(toolBoxTools.currentTool.equals(UITools.SELECTION_TOOL));
            yield* InDesign.selectTool('HAND_TOOL');
            assert.isTrue(toolBoxTools.currentTool.equals(UITools.HAND_TOOL));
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
        'refuses a body that awaits, and makes none of the edits that follow its wait',
        Effect.fnUntraced(function* () {
            const edit = vi.fn<() => void>();
            const loaded = yield* Deferred.make<void>();
            assert.include(yield* Effect.flip(InDesign.commit('Late edit', Effect.andThen(Deferred.await(loaded), Effect.sync(edit)))), { _tag: 'ObjectModelError', subject: 'Late edit' });
            yield* Deferred.succeed(loaded, undefined);
            yield* TestClock.withLive(Effect.sleep('5 millis'));
            assert.isEmpty(edit.mock.calls);
        }),
    );

    it.effect(
        'replaces a stale listener of its own name once, adds one listener per target and event however often it is asked, and hands each stream the events of its own target and types',
        Effect.fnUntraced(function* () {
            const remove = vi.fn<() => void>();
            const add = vi.fn<(type: string, listener: (event: unknown) => void, captures: boolean, options: { readonly name: string }) => void>();
            const document = Option.liftPredicate(FakeInDesign.domObject('Document', '/document[@id=7]', { createTOC: () => undefined, eventListeners: { itemByName: () => ({ isValid: true, remove }), add } }), InDesign.is.Document).pipe(Option.getOrThrow);
            const takeFirst = (types: Parameters<typeof InDesign.listen>[1]) => InDesign.listen(document, types).pipe(Stream.take(1), Stream.runCollect, Effect.forkScoped({ startImmediately: true }));
            const opened = yield* takeFirst(['afterOpen']);
            const closed = yield* takeFirst(['afterOpen', 'afterClose']);
            const fire = (at: number, event: string) => add.mock.calls[at]?.[1](event);
            fire(1, 'closed');
            fire(0, 'opened');
            assert.deepStrictEqual<readonly unknown[]>([yield* Fiber.join(opened), yield* Fiber.join(closed)], [['opened'], ['closed']]);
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

    // --- [RENDERS]

    it.effect(
        'refuses a master spread page before exporting anything',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const exportFile = vi.fn<(format: unknown, destination: string) => void>();
            const page = FakeInDesign.domObject('Page', '/masterSpread[0]/page[0]', { documentOffset: 0, parent: FakeInDesign.domObject('MasterSpread', '/masterSpread[0]', { namePrefix: 'A', exportFile }), exportFile });
            Object.assign(app, { doScript: () => page });
            const failed = yield* Effect.flip(InDesign.render(yield* Specifier.parse('/masterSpread[0]/page[0]'), { nativePath: '/proof/page.png' }).pipe(Effect.provideService(UxpHost, FILES)));
            assert.strictEqual(failed._tag, 'SearchError');
            assert.isEmpty(exportFile.mock.calls);
        }),
    );

    it.effect.each([
        { written: 13, outcome: 'Exported' },
        { written: 0, outcome: 'Refused' },
    ])(
        'exports the fifth document page alone, fails on $written exported bytes as $outcome, and restores the PNG preferences',
        Effect.fnUntraced(function* ({ written, outcome }) {
            const [{ app }, { ExportFormat, PNGExportRangeEnum }, path] = yield* Effect.all([FakeInDesign, InDesign, Path.Path]);
            const destination = path.join(yield* temporaryFolder({}), 'page.png');
            const pngExportPreferences: Record<string, unknown> = {
                pngColorSpace: 'CMYK',
                pngQuality: 'LOW',
                transparentBackground: true,
                antiAlias: false,
                useDocumentBleeds: true,
                simulateOverprint: true,
                pngExportRange: 'ALL',
                pngSuffix: 'old',
                exportingHiddenSpread: false,
                exportResolution: 300,
                pageString: '10',
                exportingSpread: true,
            };
            const prior = { ...pngExportPreferences };
            const exportFile = vi.fn<(format: unknown, file: string) => void>((_format, file) => {
                assert.deepStrictEqual<readonly unknown[]>([pngExportPreferences['pageString'], pngExportPreferences['exportingSpread'], pngExportPreferences['pngExportRange']], ['+5', false, PNGExportRangeEnum.EXPORT_RANGE]);
                writeFileSync(file, new Uint8Array(written));
            });
            const document = FakeInDesign.domObject('Document', '/document[0]', { createTOC: () => undefined, exportFile });
            const page = FakeInDesign.domObject('Page', '/document[0]/page[4]', { documentOffset: 4, parent: FakeInDesign.domObject('Spread', '/document[0]/spread[2]', { spreadHidden: false, parent: document }) });
            Object.assign(app, { doScript: () => page, pngExportPreferences });
            const exported = yield* InDesign.render(yield* Specifier.parse('/document[0]/page[4]'), { nativePath: destination }).pipe(Effect.provideService(UxpHost, FILES), Effect.match({ onSuccess: () => 'Exported', onFailure: (failed) => failed.reason._tag }));
            assert.strictEqual(exported, outcome);
            assert.deepStrictEqual(exportFile.mock.calls, [[ExportFormat.PNG_FORMAT, destination]]);
            assert.deepStrictEqual(pngExportPreferences, prior);
        }, Effect.provide(layer)),
    );
});
