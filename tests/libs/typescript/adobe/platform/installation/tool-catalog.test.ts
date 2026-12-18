import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { readToolCatalog } from '@rasm/adobe-installation/tool-catalog';
import { Effect, FileSystem, Option, Path, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CATALOGS = [
    {
        meta: { host: 'phxs' },
        items: [
            { name: 'Brush Tool', itemId: 'paintbrushTool', context: { trigger: 'tool_technique' }, cmHelpXDetail: [{ id: 'photoshop/using/tool-techniques/brush-tool' }] },
            { name: 'Ruler Tool', itemId: 'rulerTool', context: { trigger: 'tool_technique' } },
            { name: 'Zoom Tool', itemId: 'zoomTool', context: { trigger: 'tool_technique' }, cmHelpXDetail: [{ id: '' }] },
            { name: 'Panel Tip', itemId: 'uniqueNonToolTechnique', context: { trigger: 'panel_tip' } },
            { name: 'Contextless Item', itemId: 'contextlessTool' },
            { name: 'Nameless Tool', itemId: '', context: { trigger: 'tool_technique' } },
        ],
    },
    { meta: { host: 'ilst' }, items: [{ name: 'Paintbrush Tool', itemId: 'Adobe Brush Tool', context: { trigger: 'tool_technique' }, cmHelpXDetail: [{ id: 'illustrator/using/tool-techniques/paintbrush-tool' }] }] },
];

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const installCatalogs = Effect.fnUntraced(function* (catalogs: readonly unknown[]) {
    const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const bundle = path.join(yield* files.makeTempDirectoryScoped(), 'Adobe Sketch.app');
    yield* Effect.forEach(
        catalogs,
        Effect.fnUntraced(function* (catalog, index) {
            const folder = path.join(bundle, 'Contents', 'Required', 'UXP', 'com.adobe.unifiedpanel', 'locale', 'en', `${index}`);
            yield* files.makeDirectory(folder, { recursive: true });
            yield* files.writeFileString(path.join(folder, 'curatedContent.json'), yield* Schema.encodeEffect(Json)(catalog));
        }),
        { discard: true },
    );
    return pathToFileURL(`${bundle}/`);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readToolCatalog, () => {
    it.effect.each([
        {
            urlSchemes: Option.some(['adbps', 'adobe+phxs', 'adbps+beta']),
            expected: [
                ['paintbrushTool', { label: 'Brush Tool', help: 'https://helpx.adobe.com/photoshop/using/tool-techniques/brush-tool.html' }],
                ['rulerTool', { label: 'Ruler Tool' }],
                ['zoomTool', { label: 'Zoom Tool' }],
            ],
        },
        { urlSchemes: Option.some(['adbai', 'ADOBE+ILST']), expected: [['Adobe Brush Tool', { label: 'Paintbrush Tool', help: 'https://helpx.adobe.com/illustrator/using/tool-techniques/paintbrush-tool.html' }]] },
        { urlSchemes: Option.some(['adbid']), expected: [] },
        { urlSchemes: Option.none(), expected: [] },
    ])(
        'lists tools of the application that opens $urlSchemes',
        Effect.fnUntraced(function* ({ urlSchemes, expected }) {
            assert.deepStrictEqual<unknown>(yield* readToolCatalog({ url: yield* installCatalogs(CATALOGS), urlSchemes }), expected);
        }, Effect.provide(layer)),
    );

    it.effect(
        'refuses a catalog that names no application',
        Effect.fnUntraced(function* () {
            const refused = yield* Effect.flip(readToolCatalog({ url: yield* installCatalogs([{ items: [] }]), urlSchemes: Option.some(['adobe+phxs']) }));
            assert.strictEqual(refused._tag, 'SchemaError');
        }, Effect.provide(layer)),
    );
});
