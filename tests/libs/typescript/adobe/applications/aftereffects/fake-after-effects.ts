import { layer } from '@effect/vitest';
import { AfterEffects } from '@rasm/aftereffects/application';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import { Context, Effect, FiberSet, Layer, Option, Struct } from 'effect';
import { vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const RQItemStatus = { NEEDS_OUTPUT: 2613, UNQUEUED: 2614, QUEUED: 2615, RENDERING: 2616, USER_STOPPED: 2617, ERR_STOPPED: 2618, DONE: 2619 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class CompItem {
    readonly id: number;
    readonly width = 64;
    readonly height = 48;
    readonly layers: { readonly 1: { readonly id: number; readonly containingComp: CompItem }; readonly length: 1 };
    readonly time: number;
    readonly frames: { readonly time: number; readonly path: string; readonly resolution: readonly number[] }[] = [];
    readonly #files: Map<string, ArrayBuffer>;
    resolutionFactor: readonly [number, number];

    constructor(files: Map<string, ArrayBuffer>, id: number, layerId: number, preview: { readonly time: number; readonly resolution: readonly [number, number] }) {
        this.#files = files;
        this.id = id;
        this.layers = { 1: { id: layerId, containingComp: this }, length: 1 };
        this.time = preview.time;
        this.resolutionFactor = preview.resolution;
    }

    saveFrameToPng(time: number, path: string) {
        const {
            resolutionFactor: [horizontal, vertical],
        } = this;
        return {
            wait: () => {
                const header = new DataView(new ArrayBuffer(24));
                header.setUint32(16, this.width / horizontal);
                header.setUint32(20, this.height / vertical);
                this.#files.set(path, header.buffer);
                this.frames.push({ time, path, resolution: [horizontal, vertical] });
            },
        };
    }
}
class FolderItem {
    readonly id = 99;
}
class FootageItem {
    readonly id = 98;
}

class RenderQueueItem {
    readonly templates = ['Best Settings', 'Draft Settings'];
    readonly comp: CompItem;
    readonly #queue: RenderQueue;
    readonly #module = {
        templates: ['Lossless', 'Alpha Only'],
        template: 'Lossless',
        path: '',
        get file() {
            return this.path;
        },
        set file(file: string) {
            this.path = file;
            this.queueItem();
        },
        queueItem: () => this.report('QUEUED'),
        applyTemplate(template: string) {
            Object.assign(this, { template, path: '' });
            return true;
        },
    };
    template = 'Best Settings';
    timeSpanStart = 0;
    timeSpanDuration = 9;
    skipFrames = 0;
    status: number = RQItemStatus.NEEDS_OUTPUT;

    constructor(queue: RenderQueue, comp: CompItem) {
        this.#queue = queue;
        this.comp = comp;
    }

    get film() {
        const { file, template } = this.#module;
        const { timeSpanStart, timeSpanDuration, skipFrames } = this;
        return { composition: this.comp.id, file, renderSettings: this.template, outputModule: template, timeSpanStart, timeSpanDuration, skipFrames };
    }
    get render() {
        return this.status === RQItemStatus.QUEUED;
    }
    set render(render: boolean) {
        this.#queue.assertStopped();
        this.status = [render ? RQItemStatus.QUEUED : RQItemStatus.UNQUEUED].find(() => this.#module.file !== '') ?? RQItemStatus.NEEDS_OUTPUT;
    }

    applyTemplate(template: string) {
        Object.assign(this, { template, timeSpanStart: 0, timeSpanDuration: 9, skipFrames: 0 });
        return true;
    }
    outputModule(index: 1) {
        return { 1: this.#module }[index];
    }
    report(status: keyof typeof RQItemStatus) {
        this.status = RQItemStatus[status];
    }
    remove() {
        this.#queue.assertStopped();
        this.#queue.queuedItems.splice(this.#queue.queuedItems.indexOf(this), 1);
        return true;
    }
}

class RenderQueue {
    readonly queuedItems: RenderQueueItem[] = [];
    readonly films: RenderQueueItem['film'][] = [];
    readonly sent: { readonly start: boolean; readonly films: readonly RenderQueueItem['film'][] }[] = [];
    readonly items = {
        add: (comp: CompItem) => {
            const item = new RenderQueueItem(this, comp);
            this.queuedItems.push(item);
            return item;
        },
    };
    readonly #files: Map<string, ArrayBuffer>;
    readonly #defer: (work: () => void) => unknown;
    end: keyof typeof RQItemStatus = 'DONE';
    lastError = '';
    rendering = false;

    constructor(files: Map<string, ArrayBuffer>, defer: (work: () => void) => unknown) {
        this.#files = files;
        this.#defer = defer;
    }

    get numItems() {
        return this.queuedItems.length;
    }
    get statuses() {
        return this.queuedItems.map(Struct.get('status'));
    }

    assertStopped() {
        return Option.liftPredicate(this, ({ rendering }) => !rendering).pipe(Option.getOrThrowWith(() => new Error('Can not change the render queue while it renders')));
    }
    item(index: number) {
        return this.queuedItems[index - 1];
    }
    queueInAME(start: boolean) {
        this.sent.push({ start, films: this.queuedItems.filter(Struct.get('render')).map(Struct.get('film')) });
        return true;
    }
    renderAsync() {
        const queued = this.queuedItems.filter(Struct.get('render'));
        this.rendering = queued.length > 0;
        queued.forEach((item) => {
            item.report('RENDERING');
        });
        this.#defer(() => {
            this.#report(this.end);
        });
        return this.rendering;
    }
    stopRendering() {
        this.#report('USER_STOPPED');
        return true;
    }
    #report(end: RenderQueue['end']) {
        const rendered = this.queuedItems.filter(({ status }) => status === RQItemStatus.RENDERING);
        const films = end === 'DONE' ? rendered.map(Struct.get('film')) : [];
        this.films.push(...films);
        films.forEach(({ file }) => {
            this.#files.set(file, new ArrayBuffer(0));
        });
        rendered.forEach((item) => {
            item.report(end);
        });
        this.#defer(() => {
            this.rendering = this.statuses.includes(RQItemStatus.RENDERING);
        });
    }
}

class FakeAfterEffects extends Context.Service<FakeAfterEffects>()('@rasm/test-aftereffects/fake-after-effects/FakeAfterEffects', {
    make: Effect.map(FiberSet.makeRuntime(), (run) => {
        const files = new Map<string, ArrayBuffer>();
        const comp = new CompItem(files, 17, 25, { time: 7.5, resolution: [2, 4] });
        const other = new CompItem(files, 31, 49, { time: 13.25, resolution: [3, 5] });
        const folder = new FolderItem();
        const footage = new FootageItem();
        const renderQueue = new RenderQueue(files, (work) => run(Effect.andThen(Effect.yieldNow, Effect.sync(work))));
        renderQueue.items.add(comp).report('DONE');
        renderQueue.items.add(comp).outputModule(1).file = '/plugin-temp/earlier.mov';
        const app = {
            project: { items: { 1: comp, 2: other, 3: folder, 4: footage, length: 4 }, itemByID: (id: number) => [comp, other, folder, footage].find((item) => item.id === id), layerByID: (id: number) => [comp.layers[1], other.layers[1]].find((entry) => entry.id === id), renderQueue, toolType: 7 },
            beginSuppressDialogs: vi.fn<() => void>(),
            endSuppressDialogs: vi.fn<(alert: boolean) => void>(),
            beginUndoGroup: vi.fn<(label: string) => void>(),
            endUndoGroup: vi.fn<() => void>(),
        };
        const entry = (nativePath: string) => ({ nativePath, isFile: true, read: () => Promise.resolve(files.get(nativePath)), delete: () => Promise.resolve(0) });
        const temporary = { nativePath: '/plugin-temp', createFile: (name: string) => Promise.resolve(entry(`/plugin-temp/${name}`)), getEntry: (name: string) => (files.has(`/plugin-temp/${name}`) ? Promise.resolve(entry(`/plugin-temp/${name}`)) : Promise.reject(new Error(`Could not find an entry of '${name}'`))) };
        const uxp = { storage: { formats: { binary: 'binary' }, localFileSystem: { getTemporaryFolder: () => Effect.runPromise(Effect.as(Effect.yieldNow, temporary)) } } };
        vi.stubGlobal('require', fakeRequire({ uxp, aftereffects: { app, CompItem, FolderItem, FootageItem, RQItemStatus, ToolType: { Tool_Pen: 7, Tool_Arrow: 13 } } }));
        return { app, comp, other, folder, footage, renderQueue };
    }),
}) {
    static readonly layer: Layer.Layer<AfterEffects | FakeAfterEffects, Layer.Error<typeof AfterEffects.layer>> = AfterEffects.layer.pipe(Layer.provideMerge(Layer.merge(Layer.effect(this, this.make), fakeUxpHost)));
    static readonly suite = layer(this.layer, { buildPerTest: true, excludeTestServices: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeAfterEffects };
