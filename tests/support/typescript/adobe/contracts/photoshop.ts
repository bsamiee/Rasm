import { Schema } from 'effect';
import type { action, app, constants, core, imaging } from 'photoshop';
import type { Layer } from 'photoshop/dom/Layer';
import { HostContract } from '#/host-contract';

// --- [TYPES] ---------------------------------------------------------------------------

declare const resolve: (specifier: string) => Layer;

// --- [FIXTURES] ------------------------------------------------------------------------

const photoshopContract = new HostContract({
    application: 'PHSP',
    module: 'photoshop',
    state: Schema.Struct({ background: Schema.Int, document: Schema.Int, group: Schema.Int, layer: Schema.Int }),
    open: async (host: { readonly action: typeof action; readonly app: typeof app; readonly constants: typeof constants; readonly core: typeof core; readonly imaging: typeof imaging }) => {
        const document = await host.app.createDocument({ width: 64, height: 48, resolution: 72, mode: host.constants.NewDocumentMode.RGB, fill: host.constants.DocumentFill.WHITE });
        const layer = await document?.createLayer();
        const group = await document?.createLayerGroup({ fromLayers: layer === undefined || layer === null ? [] : [layer] });
        return { background: document?.backgroundLayer?.id ?? 0, document: document?.id ?? 0, group: group?.id ?? 0, layer: layer?.id ?? 0 };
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
        { name: 'names the class of a document and a layer in typename', run: ({ app: { documents } }, { document }) => documents.filter(({ id }) => id === document).flatMap((documentObject) => [documentObject.typename, documentObject.layers[0]?.typename]), expected: () => ['Document', 'Layer'] },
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
        {
            name: 'lists the background layer at index 0, and leaves out a property an element lacks',
            run: async ({ action: actions }, { background, document, group, layer }) => {
                const [{ list }]: readonly [{ readonly list: readonly Readonly<Record<string, unknown>>[] }] = Object.assign(
                    [{ list: [] }] as const,
                    await actions.batchPlay([{ _obj: 'multiGet', _target: { _ref: 'document', _id: document }, extendedReference: [['layerID', 'textKey'], { _obj: 'layer', index: 0, count: -1 }], options: { failOnMissingProperty: false, failOnMissingElement: false } }], {}),
                );
                return [background, group, layer].map((id) => list.filter((each) => each['layerID'] === id).map((each) => 'textKey' in each));
            },
            expected: () => [[false], [false], [false]],
        },
        {
            name: 'reads scaled pixels chunk by chunk and encodes them as JPEG bytes',
            run: async ({ imaging: images }, { document }) => {
                const { imageData } = await images.getPixels({ documentID: document, targetSize: { height: 24 }, applyAlpha: true, colorSpace: 'RGB', componentSize: 8 });
                const { width, height, components, pixelFormat } = imageData;
                const data = await imageData.getData({ chunky: true });
                const jpeg = await images.encodeImageData({ imageData });
                await Promise.resolve(imageData.dispose());
                return [[width, height, components, pixelFormat], data.length, jpeg instanceof Uint8Array, [jpeg[0] ?? 0, jpeg[1] ?? 0]];
            },
            expected: () => [[32, 24, 3, 'RGB'], 2304, true, [0xff, 0xd8]],
        },
        {
            name: 'hands out one object per channel, and finds the first of two of one name',
            run: ({ app: photoshop }, { document }) =>
                photoshop.documents
                    .filter(({ id }) => id === document)
                    .flatMap(({ channels }) => {
                        const added = [channels.add(), channels.add()].map((channel) => Object.assign(channel, { name: 'Mask' }));
                        return [...added.map((channel) => channels.filter((each) => each === channel).length), channels.getByName('Mask') === added[0]];
                    }),
            expected: () => [1, 1, true],
        },
        {
            name: 'takes a step for an action while no action is recorded',
            run: async ({ action: actions }) => {
                await actions.recordAction({ name: 'Contract', methodName: 'contract' }, { _obj: 'contract' });
                return 'taken';
            },
            expected: () => 'taken',
        },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { photoshopContract };
