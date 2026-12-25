import type uxp from 'adobe:uxp';
import { Schema } from 'effect';
import { HostContract } from '#/host-contract';

// --- [TYPES] ---------------------------------------------------------------------------

interface Composition {
    readonly id: number;
    resolutionFactor: readonly number[];
    readonly layers: ArrayLike<{ readonly id: number }> & { readonly addNull: () => { readonly id: number } };
    readonly remove: () => void;
    readonly saveFrameToPng: (seconds: number, path: string) => { readonly wait: () => void };
}
interface RenderQueueItem {
    readonly render: boolean;
    readonly status: number;
    readonly templates: readonly string[];
    readonly onStatus: (listener: () => void) => void;
    readonly outputModule: (index: number) => { file: string; readonly templates: readonly string[] };
    readonly remove: () => void;
}
declare const require: (id: 'uxp') => typeof uxp;
declare const resolve: (specifier: string) => { readonly id: number };

// --- [FIXTURES] ------------------------------------------------------------------------

const afterEffectsContract = new HostContract({
    application: 'AEFT',
    module: 'aftereffects',
    state: Schema.Struct({ composition: Schema.Int, layer: Schema.Int }),
    open: ({
        app,
    }: {
        readonly app: {
            readonly project: {
                readonly items: { readonly addComp: (name: string, width: number, height: number, pixelAspect: number, duration: number, frameRate: number) => Composition };
                readonly itemByID: (id: number) => Composition;
                readonly layerByID: (id: number) => { readonly containingComp: Composition };
                readonly renderQueue: { readonly items: { readonly add: (composition: Composition) => RenderQueueItem }; readonly item: (index: number) => RenderQueueItem; readonly numItems: number; readonly renderAsync: (skipCheck: boolean) => boolean; readonly rendering: boolean };
                readonly toolType: number;
            };
        };
        readonly RQItemStatus: Readonly<Record<'DONE' | 'ERR_STOPPED' | 'QUEUED' | 'UNQUEUED' | 'USER_STOPPED', number>>;
        readonly ToolType: Readonly<Record<string, number>>;
    }) => {
        const composition = app.project.items.addComp('Contract', 64, 48, 1, 1, 24);
        return { composition: composition.id, layer: composition.layers.addNull().id };
    },
    close: ({ app }, { composition }) => {
        app.project.itemByID(composition).remove();
    },
    cases: [
        { name: 'answers a composition by its id, its constructor naming its class', run: ({ app }, { composition }) => app.project.itemByID(composition).constructor.name, expected: () => 'CompItem' },
        { name: 'holds the first layer of a composition at index 1', run: ({ app }, { composition }) => app.project.itemByID(composition).layers[1]?.id, expected: ({ layer }) => layer },
        { name: 'finds a layer by its id in the composition holding it', run: ({ app }, { layer }) => app.project.layerByID(layer).containingComp.id, expected: ({ composition }) => composition },
        { name: 'states the active tool as one of its numbered tool types', run: ({ app, ToolType }) => Object.values(ToolType).includes(app.project.toolType), expected: () => true },
        { name: 'resolves a layer by a zero-based index inside its composition', run: (_, { composition }) => resolve(`/project/item[@id=${composition}]/layer[0]`).id, expected: ({ layer }) => layer },
        {
            name: 'writes a frame by the end of its wait, sampled by a resolution factor that can be put back',
            run: async ({ app }, { composition: id }) => {
                const { localFileSystem, formats } = require('uxp').storage;
                const folder = await localFileSystem.getTemporaryFolder();
                const frame = await folder.createFile('contract.png', { overwrite: true });
                const composition = app.project.itemByID(id);
                const before = composition.resolutionFactor;
                composition.resolutionFactor = [2, 2];
                composition.saveFrameToPng(0, frame.nativePath).wait();
                composition.resolutionFactor = before;
                const contents = await frame.read({ format: formats.binary });
                const size = typeof contents === 'string' ? [] : [16, 20].map((offset) => new DataView(contents).getUint32(offset));
                await frame.delete();
                return [...size, composition.resolutionFactor.join() === before.join()];
            },
            expected: () => [32, 24, true],
        },
        {
            name: 'renders the ticked item of its queue to a file, tells its end by status, and takes changes again once the queue stopped',
            run: async ({ app, RQItemStatus: { DONE, ERR_STOPPED, QUEUED, UNQUEUED, USER_STOPPED } }, { composition: id }) => {
                const { renderQueue } = app.project;
                const folder = await require('uxp').storage.localFileSystem.getTemporaryFolder();
                const waitUntil = async (holds: () => boolean): Promise<void> => {
                    await folder.getEntries();
                    await (holds() ? undefined : waitUntil(holds));
                };
                const composition = app.project.itemByID(id);
                const waiting = renderQueue.items.add(composition);
                const ticked = Array.from({ length: renderQueue.numItems }, (_, index) => renderQueue.item(index + 1)).filter(({ render }) => render);
                const tick = (render: boolean) => {
                    ticked.forEach((item) => {
                        Object.assign(item, { render });
                    });
                };
                tick(false);
                const unticked = waiting.status;
                const item = renderQueue.items.add(composition);
                const output = item.outputModule(1);
                output.file = `${folder.nativePath}/contract.mov`;
                const reported = { status: item.status };
                item.onStatus(() => {
                    Object.assign(reported, { status: item.status });
                });
                renderQueue.renderAsync(false);
                await waitUntil(() => [DONE, ERR_STOPPED, USER_STOPPED].includes(reported.status));
                await waitUntil(() => !renderQueue.rendering);
                const film = await folder.getEntry(output.file.split('/').at(-1) ?? '');
                await film.delete();
                const templates = [item.templates, output.templates].map((names) => names.length > 0 && names.every((name) => typeof name === 'string'));
                item.remove();
                tick(true);
                const states = [unticked === UNQUEUED, reported.status === DONE, film.isFile, waiting.status === QUEUED];
                waiting.remove();
                return [...states, ...templates];
            },
            expected: () => [true, true, true, true, true, true],
        },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterEffectsContract };
