import { AfterEffects } from '@rasm/aftereffects/scripting/application';
import { Specifier } from '@rasm/object-model/specifier';
import { hostRequire } from '@rasm/testing/adobe/host-require';
import { Effect, Schema } from 'effect';
import { vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

class CompItem {
    readonly id: number;
    readonly time = 7.5;
    resolutionFactor: readonly [number, number] = [2, 4];
    readonly layers: { readonly 1: { readonly id: number; readonly containingComp: CompItem }; readonly length: number };
    readonly saveFrameToPng = vi.fn<(time: number, path: string) => { readonly wait: () => readonly [number, number] }>(() => ({ wait: this.wait }));
    readonly wait = vi.fn<() => readonly [number, number]>(() => this.resolutionFactor);

    constructor(id: number, layer: number) {
        this.id = id;
        this.layers = { 1: { id: layer, containingComp: this }, length: 1 };
    }
}
class FolderItem {
    readonly id = 99;
}
class FootageItem {
    readonly id = 98;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Host = {
    requested: Schema.decodeSync(Specifier.FromString),
    hosted: () => {
        const comp = new CompItem(17, 25);
        const other = new CompItem(31, 49);
        const folder = new FolderItem();
        const footage = new FootageItem();
        const items = [comp, other, folder, footage];
        const app = {
            project: { typename: 'Project', items: { 1: comp, 2: other, 3: folder, 4: footage, length: items.length }, itemByID: (id: number) => items.find((item) => item.id === id), layerByID: (id: number) => [comp.layers[1], other.layers[1]].find((item) => item.id === id), toolType: 7 },
            beginSuppressDialogs: vi.fn<() => void>(),
            endSuppressDialogs: vi.fn<(alert: boolean) => void>(),
            beginUndoGroup: vi.fn<(label: string) => void>(),
            endUndoGroup: vi.fn<() => void>(),
        };
        const module = { app, CompItem, FolderItem, FootageItem, ToolType: { Tool_Pen: 7, Tool_Arrow: 13 } };
        vi.stubGlobal('require', hostRequire({ aftereffects: module }));
        return { app, comp, other, folder, footage, run: <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.provideServiceEffect(effect, AfterEffects, AfterEffects.make) };
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
