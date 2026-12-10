import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { readToolCatalog } from '@rasm/adobe-installation/tool-catalog';
import { Effect, FileSystem, Option, Path, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PHOTOSHOP_CATALOG = {
    meta: { host: 'phxs' },
    items: [
        { name: 'Brush Tool', itemId: 'paintbrushTool', context: { trigger: 'tool_technique' }, cmHelpXDetail: [{ id: 'photoshop/using/tool-techniques/brush-tool' }] },
        { name: 'Ruler Tool', itemId: 'rulerTool', context: { trigger: 'tool_technique' } },
        { name: 'Zoom Tool', itemId: 'zoomTool', context: { trigger: 'tool_technique' }, cmHelpXDetail: [{ id: '' }] },
        { name: 'Panel Tip', itemId: 'uniqueNonToolTechnique', context: { trigger: 'panel_tip' } },
        { name: 'Contextless Item', itemId: 'contextlessTool' },
        { name: 'Nameless Tool', itemId: '', context: { trigger: 'tool_technique' } },
    ],
} as const;

const ILLUSTRATOR_CATALOG = {
    meta: { host: 'ilst' },
    items: [
        { name: 'Paintbrush Tool', itemId: 'Adobe Brush Tool', context: { trigger: 'tool_technique' }, cmHelpXDetail: [{ id: 'illustrator/using/tool-techniques/paintbrush-tool' }] },
        { name: 'Other Trigger', itemId: 'illustratorGuide', context: { trigger: 'onboarding' } },
    ],
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readToolCatalog, () => {
    it.effect.each([
        {
            label: 'Photoshop catalog matching lowercase scheme',
            schemes: Option.some(['adbps', 'adobe+phxs', 'adbps+beta']),
            expected: [
                ['paintbrushTool', { label: 'Brush Tool', help: 'https://helpx.adobe.com/photoshop/using/tool-techniques/brush-tool.html' }],
                ['rulerTool', { label: 'Ruler Tool' }],
                ['zoomTool', { label: 'Zoom Tool' }],
            ],
        },
        {
            label: 'Photoshop catalog matching uppercase scheme',
            schemes: Option.some(['ADOBE+PHXS']),
            expected: [
                ['paintbrushTool', { label: 'Brush Tool', help: 'https://helpx.adobe.com/photoshop/using/tool-techniques/brush-tool.html' }],
                ['rulerTool', { label: 'Ruler Tool' }],
                ['zoomTool', { label: 'Zoom Tool' }],
            ],
        },
        {
            label: 'Illustrator catalog while excluding sibling host catalog and non-tool triggers',
            schemes: Option.some(['adbai', 'adobe+ilst']),
            expected: [['Adobe Brush Tool', { label: 'Paintbrush Tool', help: 'https://helpx.adobe.com/illustrator/using/tool-techniques/paintbrush-tool.html' }]],
        },
        {
            label: 'non-matching host scheme returning no entries',
            schemes: Option.some(['adobe+id']),
            expected: [],
        },
    ] as const)(
        'returns exact tool_technique rows for $label',
        Effect.fnUntraced(function* ({ schemes, expected }) {
            const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const bundle = path.join(yield* files.makeTempDirectoryScoped(), 'Adobe Host.app');
            const locale = path.join(bundle, 'Contents', 'Required', 'UXP', 'com.adobe.unifiedpanel', 'locale', 'en');
            yield* Effect.forEach(
                [
                    ['phxs', PHOTOSHOP_CATALOG],
                    ['ilst', ILLUSTRATOR_CATALOG],
                ] as const,
                Effect.fnUntraced(function* ([name, catalog]) {
                    const folder = path.join(locale, name);
                    yield* files.makeDirectory(folder, { recursive: true });
                    yield* files.writeFileString(path.join(folder, 'curatedContent.json'), yield* Schema.encodeEffect(Json)(catalog));
                }),
            );
            const rows = yield* readToolCatalog({ url: pathToFileURL(`${bundle}/`), urlSchemes: schemes });
            assert.deepStrictEqual(rows, [...expected]);
        }, Effect.provide(layer)),
    );

    it.effect.each([
        { label: 'absent urlSchemes', urlSchemes: Option.none() },
        { label: 'empty urlSchemes', urlSchemes: Option.some([]) },
    ])(
        'returns empty array without reading disk for $label',
        Effect.fnUntraced(function* ({ urlSchemes }) {
            const rows = yield* readToolCatalog({ url: pathToFileURL('/nonexistent/Adobe.app/'), urlSchemes }).pipe(Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({})));
            assert.deepStrictEqual(rows, []);
        }, Effect.provide(layer)),
    );
});
