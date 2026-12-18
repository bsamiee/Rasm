import { assert, it } from '@effect/vitest';
import { Uxp } from '@rasm/testing/adobe/uxp';
import { UxpHost } from '@rasm/uxp/host';
import { Effect, Result } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { dom, hosted, requested } = Host;
const { default: fs } = await import('adobe:fs');
const { default: uxp } = await import('adobe:uxp');
const { render } = await import('@rasm/indesign/render');
const { InDesign } = await import('@rasm/indesign/scripting/application');

const withReadFile =
    (readFileSync: (file: string) => Uint8Array) =>
    <A, E, R>(effect: Effect.Effect<A, E, R>) =>
        effect.pipe(Effect.provideService(UxpHost, { uxp, fs }), Uxp.withRequire({ fs: { readFileSync } }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('rejects a master-spread page before exporting', () => {
    const exportFile = vi.fn<(...args: readonly unknown[]) => void>();
    const readFileSync = vi.fn<(filename: string) => Uint8Array>(() => new Uint8Array([1]));
    const page = dom('Page', '/masterSpread[0]/page[0]', { documentOffset: 0, parent: dom('MasterSpread', '/masterSpread[0]', { namePrefix: 'A', exportFile }), exportFile });
    return hosted(
        Effect.gen(function* () {
            const failure = yield* Effect.flip(render(requested('/masterSpread[0]/page[0]'), '/tmp/page.png'));
            assert.include(failure, { _tag: 'SearchError', subject: 'document, document page, spread, or page item' });
            assert.strictEqual(exportFile.mock.calls.length, 0);
            assert.strictEqual(readFileSync.mock.calls.length, 0);
        }).pipe(withReadFile(readFileSync)),
        { doScript: () => page },
    );
});

it.effect.each([
    { length: 0, expected: { tag: 'ObjectModelError', reason: 'Refused', subject: 'PNG export of /document[0]/page[4]' } },
    { length: 13, expected: { tag: 'Success' } },
])('exports a page using its document offset, verifies $length bytes, and restores preferences', ({ length, expected }) => {
    const pngExportPreferences = { pngColorSpace: 'CMYK', pngQuality: 'LOW', transparentBackground: true, antiAlias: false, useDocumentBleeds: true, simulateOverprint: true, pngExportRange: 'ALL', pngSuffix: 'old', exportingHiddenSpread: false, exportResolution: 300, pageString: '10', exportingSpread: true };
    const prior = { ...pngExportPreferences };
    const path = '/tmp/page.png';
    const exportFile = vi.fn<(format: unknown, destination: unknown) => void>(() => {
        assert.include(pngExportPreferences, { pageString: '+5', exportingSpread: false, exportResolution: 72, transparentBackground: false, pngSuffix: '' });
    });
    const parent = dom('Document', '/document[0]', { createTOC: () => undefined, exportFile });
    const page = dom('Page', '/document[0]/page[4]', { documentOffset: 4, parent: { toSpecifier: () => '/document[0]/spread[2]', spreadHidden: false, parent } });
    const readFileSync = vi.fn<(filename: string) => Uint8Array>(() => new Uint8Array(length));
    return hosted(
        Effect.gen(function* () {
            const result = yield* Effect.result(render(requested('/document[0]/page[4]'), path));
            assert.deepStrictEqual(Result.match(result, { onFailure: (error) => ({ tag: error._tag, reason: error.reason._tag, subject: error.subject }), onSuccess: () => ({ tag: 'Success' }) }), expected);
            const { ExportFormat } = yield* InDesign;
            assert.deepStrictEqual(exportFile.mock.calls, [[ExportFormat.PNG_FORMAT, path]]);
            assert.deepStrictEqual(readFileSync.mock.calls, [[path]]);
            assert.deepStrictEqual(pngExportPreferences, prior);
        }).pipe(withReadFile(readFileSync)),
        { doScript: () => page, pngExportPreferences },
    );
});
