import { layer } from '@effect/vitest';
import { AfterEffects } from '@rasm/aftereffects/application';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import { Context, Effect, Layer } from 'effect';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

class CompItem {
    readonly id: number;
    readonly layers: { readonly 1: { readonly id: number; readonly containingComp: CompItem }; readonly length: 1 };
    readonly time: number;
    readonly frames: { readonly time: number; readonly path: string; readonly resolution: readonly number[] }[] = [];
    resolutionFactor: readonly [number, number];

    constructor(id: number, layerId: number, preview: { readonly time: number; readonly resolution: readonly [number, number] }) {
        this.id = id;
        this.layers = { 1: { id: layerId, containingComp: this }, length: 1 };
        this.time = preview.time;
        this.resolutionFactor = preview.resolution;
    }

    saveFrameToPng(time: number, path: string) {
        return { wait: () => this.frames.push({ time, path, resolution: this.resolutionFactor }) };
    }
}
class FolderItem {
    readonly id = 99;
}
class FootageItem {
    readonly id = 98;
}

class FakeAfterEffects extends Context.Service<FakeAfterEffects>()('@rasm/test-aftereffects/fake-after-effects/FakeAfterEffects', {
    make: Effect.sync(() => {
        const comp = new CompItem(17, 25, { time: 7.5, resolution: [2, 4] });
        const other = new CompItem(31, 49, { time: 13.25, resolution: [3, 5] });
        const folder = new FolderItem();
        const footage = new FootageItem();
        const app = {
            project: { items: { 1: comp, 2: other, 3: folder, 4: footage, length: 4 }, itemByID: (id: number) => [comp, other, folder, footage].find((item) => item.id === id), layerByID: (id: number) => [comp.layers[1], other.layers[1]].find((entry) => entry.id === id), toolType: 7 },
            beginSuppressDialogs: vi.fn<() => void>(),
            endSuppressDialogs: vi.fn<(alert: boolean) => void>(),
            beginUndoGroup: vi.fn<(label: string) => void>(),
            endUndoGroup: vi.fn<() => void>(),
        };
        vi.stubGlobal('require', fakeRequire({ aftereffects: { app, CompItem, FolderItem, FootageItem, ToolType: { Tool_Pen: 7, Tool_Arrow: 13 } } }));
        return { app, comp, other, folder, footage };
    }),
}) {
    static readonly layer: Layer.Layer<AfterEffects | FakeAfterEffects, Layer.Error<typeof AfterEffects.layer>> = AfterEffects.layer.pipe(Layer.provideMerge(Layer.merge(Layer.effect(this, this.make), fakeUxpHost)));
    static readonly suite = layer(this.layer, { buildPerTest: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeAfterEffects };
