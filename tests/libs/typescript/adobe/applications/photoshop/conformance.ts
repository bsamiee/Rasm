import { HostCases } from '@rasm/testing/adobe/host-cases';
import { Schema } from 'effect';
import type { action, app, constants, core } from 'photoshop';
import type { Layer } from 'photoshop/dom/Layer';

// --- [TYPES] ---------------------------------------------------------------------------

declare const resolve: (specifier: string) => Layer;

// --- [FIXTURES] ------------------------------------------------------------------------

const conformance = new HostCases({
    application: 'PHSP',
    module: 'photoshop',
    state: Schema.Struct({ document: Schema.Int, group: Schema.Int, layer: Schema.Int }),
    open: async (host: { readonly action: typeof action; readonly app: typeof app; readonly constants: typeof constants; readonly core: typeof core }) => {
        const document = await host.app.createDocument({ width: 64, height: 48, resolution: 72, mode: host.constants.NewDocumentMode.RGB, fill: host.constants.DocumentFill.TRANSPARENT });
        const layer = await document?.createLayer();
        const group = await document?.createLayerGroup({ fromLayers: layer === undefined || layer === null ? [] : [layer] });
        return { document: document?.id ?? 0, group: group?.id ?? 0, layer: layer?.id ?? 0 };
    },
    close: (host, { document }) => host.app.documents.find(({ id }) => id === document)?.closeWithoutSaving(),
    cases: [
        { name: 'resolves a layer inside a group by its id in the document', run: (_, { document, layer }) => resolve(`/document[@id=${document}]/layer[@id=${layer}]`).id, expected: ({ layer }) => layer },
        {
            name: 'answers a grouped layer with its group as parent, and a group at the top with none',
            run: (_, { document, layer }) => {
                const { parent } = resolve(`/document[@id=${document}]/layer[@id=${layer}]`);
                return [parent?.id, parent?.parent];
            },
            expected: ({ group }) => [group, null],
        },
        { name: 'names the class of a document and a layer in typename', run: ({ app: photoshop }, { document }) => photoshop.documents.filter(({ id }) => id === document).flatMap((held) => [held.typename, held.layers[0]?.typename]), expected: () => ['Document', 'Layer'] },
        {
            name: 'answers a read of no element with an error descriptor in the reply, not a rejection',
            run: async ({ action: actions }) => {
                const [{ _obj: kind, result, message }]: readonly [Readonly<Record<string, unknown>>] = Object.assign([{}] as const, await actions.batchPlay([{ _obj: 'get', _target: [{ _ref: 'layer', _id: 2_147_483_647 }] }], {}));
                return [kind, result, typeof message];
            },
            expected: () => ['error', -25_920, 'string'],
        },
        {
            name: 'names the active tool by classId, which the typings spell classID',
            run: async ({ core: host }) => {
                const tool: Readonly<Record<string, unknown>> = await host.getActiveTool();
                return ['classId', 'key', 'title'].map((name) => typeof tool[name]);
            },
            expected: () => ['string', 'string', 'string'],
        },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { conformance };
