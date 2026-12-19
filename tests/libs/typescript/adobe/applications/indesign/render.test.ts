import { readFileSync, writeFileSync } from 'node:fs';
import { layer as nodeLayer } from '@effect/platform-node/NodeServices';
import { assert, layer } from '@effect/vitest';
import { render } from '@rasm/indesign/render';
import { InDesign } from '@rasm/indesign/scripting/application';
import { Specifier } from '@rasm/object-model/specifier';
import { hostValue } from '@rasm/testing/adobe/host-value';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpHost } from '@rasm/uxp/host';
import { Effect, Layer, Path } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign, inDesignTestLayer } from '#/fake-indesign';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = UxpHost.of({ uxp: hostValue<UxpHost['Service']['uxp']>({}), fs: hostValue<UxpHost['Service']['fs']>({ readFileSync }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.merge(inDesignTestLayer, nodeLayer), { buildPerTest: true })('render', (it) => {
    it.effect(
        'refuses a master spread page before exporting anything',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const exportFile = vi.fn<(format: unknown, destination: string) => void>();
            const page = FakeInDesign.domObject('Page', '/masterSpread[0]/page[0]', { documentOffset: 0, parent: FakeInDesign.domObject('MasterSpread', '/masterSpread[0]', { namePrefix: 'A', exportFile }), exportFile });
            Object.assign(app, { doScript: () => page });
            const failed = yield* Effect.flip(render(yield* Specifier.parse('/masterSpread[0]/page[0]'), '/proof/page.png').pipe(Effect.provideService(UxpHost, FILES)));
            assert.strictEqual(failed._tag, 'SearchError');
            assert.isEmpty(exportFile.mock.calls);
        }),
    );

    it.effect.each([
        { written: 13, outcome: 'Exported' },
        { written: 0, outcome: 'Refused' },
    ])(
        'exports the fifth document page alone at 72 ppi, fails on $written exported bytes as $outcome, and restores the PNG preferences',
        Effect.fnUntraced(function* ({ written, outcome }) {
            const [{ app }, { ExportFormat, PNGColorSpaceEnum, PNGQualityEnum, PNGExportRangeEnum }, path] = yield* Effect.all([FakeInDesign, InDesign, Path.Path]);
            const destination = path.join(yield* temporaryFolder({}), 'page.png');
            const pngExportPreferences = { pngColorSpace: 'CMYK', pngQuality: 'LOW', transparentBackground: true, antiAlias: false, useDocumentBleeds: true, simulateOverprint: true, pngExportRange: 'ALL', pngSuffix: 'old', exportingHiddenSpread: false, exportResolution: 300, pageString: '10', exportingSpread: true };
            const prior = { ...pngExportPreferences };
            const exportFile = vi.fn<(format: unknown, file: string) => void>((_format, file) => {
                assert.deepStrictEqual<object>(pngExportPreferences, {
                    pageString: '+5',
                    exportingSpread: false,
                    exportResolution: 72,
                    transparentBackground: false,
                    pngSuffix: '',
                    antiAlias: true,
                    useDocumentBleeds: false,
                    simulateOverprint: false,
                    exportingHiddenSpread: true,
                    pngColorSpace: PNGColorSpaceEnum.RGB,
                    pngQuality: PNGQualityEnum.MAXIMUM,
                    pngExportRange: PNGExportRangeEnum.EXPORT_RANGE,
                });
                writeFileSync(file, new Uint8Array(written));
            });
            const document = FakeInDesign.domObject('Document', '/document[0]', { createTOC: () => undefined, exportFile });
            const page = FakeInDesign.domObject('Page', '/document[0]/page[4]', { documentOffset: 4, parent: FakeInDesign.domObject('Spread', '/document[0]/spread[2]', { spreadHidden: false, parent: document }) });
            Object.assign(app, { doScript: () => page, pngExportPreferences });
            const exported = yield* render(yield* Specifier.parse('/document[0]/page[4]'), destination).pipe(Effect.provideService(UxpHost, FILES), Effect.match({ onSuccess: () => 'Exported', onFailure: (failed) => failed.reason._tag }));
            assert.strictEqual(exported, outcome);
            assert.deepStrictEqual(exportFile.mock.calls, [[ExportFormat.PNG_FORMAT, destination]]);
            assert.deepStrictEqual(pngExportPreferences, prior);
        }),
    );
});
