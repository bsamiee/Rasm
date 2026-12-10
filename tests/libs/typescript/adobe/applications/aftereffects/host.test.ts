import { assert, it } from '@effect/vitest';
import { render } from '@rasm/aftereffects/render';
import { AfterEffects } from '@rasm/aftereffects/scripting/application';
import { toolbar } from '@rasm/aftereffects/toolbar';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { Effect, Option, Schema } from 'effect';
import { vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const unavailable = (): never => {
    throw new Error('file operations belong to the host');
};
const WRITTEN: Parameters<typeof render>[1] = {
    nativePath: '/plugin/frame.png',
    name: 'frame.png',
    url: 'file:///plugin/frame.png',
    isEntry: true,
    isFile: true,
    isFolder: false,
    get provider() {
        return unavailable();
    },
    get mode() {
        return unavailable();
    },
    copyTo: unavailable,
    moveTo: unavailable,
    delete: unavailable,
    getMetadata: unavailable,
    read: unavailable,
    write: unavailable,
};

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const requested = Schema.decodeSync(Specifier.FromString);
const hosted = () => {
    const comp = new CompItem(17, 25);
    const other = new CompItem(31, 49);
    const folder = new FolderItem();
    const footage = new FootageItem();
    const items = [comp, other, folder, footage];
    const app = {
        project: {
            typename: 'Project',
            items: { 1: comp, 2: other, 3: folder, 4: footage, length: items.length },
            itemByID: (id: number) => items.find((item) => item.id === id),
            layerByID: (id: number) => [comp.layers[1], other.layers[1]].find((item) => item.id === id),
            toolType: 7,
        },
        beginSuppressDialogs: vi.fn<() => void>(),
        endSuppressDialogs: vi.fn<(alert: boolean) => void>(),
        beginUndoGroup: vi.fn<(label: string) => void>(),
        endUndoGroup: vi.fn<() => void>(),
    };
    const module = { app, CompItem, FolderItem, FootageItem, ToolType: { Tool_Pen: 7, Tool_Arrow: 13 } };
    return {
        app,
        comp,
        other,
        folder,
        footage,
        run: <A, E, R>(effect: Effect.Effect<A, E, R>) => effect.pipe(Effect.provide(AfterEffects.layer), UxpHostFixture.withHostRequire({ aftereffects: module })),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('translates zero-based specifier indexes to one-based AE items and layers', () => {
    const { comp, other, folder, footage, run } = hosted();
    return Effect.gen(function* () {
        const { containment } = yield* AfterEffects;
        const results = yield* Effect.forEach(['/project/item[0]', '/project/item[1]', '/project/item[2]', '/project/item[-1]', '/project/item[0]/layer[0]'], (path) => containment.resolve(requested(path)));
        assert.deepStrictEqual(results, [comp, other, folder, footage, comp.layers[1]]);
    }).pipe(run);
});

it.effect('references each project item class and its composition-relative layers', () => {
    const { comp, folder, footage, run } = hosted();
    return Effect.gen(function* () {
        const { containment } = yield* AfterEffects;
        assert.deepStrictEqual(
            [comp, folder, footage, comp.layers[1]].map((value) => Option.map(containment.reference(value), (ref) => ref.specifier)),
            [Option.some('/project/item[@id=17]'), Option.some('/project/item[@id=99]'), Option.some('/project/item[@id=98]'), Option.some('/project/item[@id=17]/layer[@id=25]')],
        );
    }).pipe(run);
});

it.effect('a global layer lookup cannot escape its owning composition', () => {
    const { comp, run } = hosted();
    return Effect.gen(function* () {
        const { containment } = yield* AfterEffects;
        const [own, other] = yield* Effect.all([containment.resolve(requested('/project/item[@id=17]/layer[@id=25]')), Effect.flip(containment.resolve(requested('/project/item[@id=17]/layer[@id=49]')))]);
        assert.strictEqual(own, comp.layers[1]);
        assert.deepStrictEqual([other.reason._tag, other.subject, other.query], ['Missing', 'layer', Option.some('/project/item[@id=17]/layer[@id=49]')]);
    }).pipe(run);
});

it.effect('restores dialog suppression on failing scoped work', () => {
    const { app, run } = hosted();
    return Effect.gen(function* () {
        yield* Effect.flip(AfterEffects.suppressDialogs.pipe(Effect.andThen(Effect.fail('failed')), Effect.scoped));
        assert.deepStrictEqual(app.beginSuppressDialogs.mock.calls, [[]]);
        assert.deepStrictEqual(app.endSuppressDialogs.mock.calls, [[false]]);
    }).pipe(run);
});

it.effect('closes an undo group even when script evaluation throws in the body', () => {
    const { app, run } = hosted();
    return Effect.gen(function* () {
        const failed = yield* Effect.flip(AfterEffects.execute('(function () {\n    throw new Error("cannot edit");\n})', 'Tint layer'));
        assert.instanceOf(failed, ObjectModelError);
        assert.deepStrictEqual([failed.reason, failed.subject], [{ _tag: 'Thrown', line: Option.some(2) }, 'cannot edit']);
        assert.deepStrictEqual(app.beginUndoGroup.mock.calls, [['Tint layer']]);
        assert.deepStrictEqual(app.endUndoGroup.mock.calls, [[]]);
    }).pipe(run);
});

it.effect('waits for a full-resolution frame before restoring the original preview resolution', () => {
    const { comp, run } = hosted();
    return Effect.gen(function* () {
        yield* render(requested('/project/item[0]'), WRITTEN);
        assert.deepStrictEqual(comp.saveFrameToPng.mock.calls, [[7.5, '/plugin/frame.png']]);
        assert.deepStrictEqual(comp.wait.mock.results, [{ type: 'return', value: [1, 1] }]);
        assert.deepStrictEqual(comp.resolutionFactor, [2, 4]);
    }).pipe(run);
});

it.effect('restores preview resolution after a failed frame export', () => {
    const { comp, run } = hosted();
    comp.wait.mockImplementation(() => {
        throw new Error('frame not written');
    });
    return Effect.gen(function* () {
        const failed = yield* Effect.flip(render(requested('/project/item[0]'), WRITTEN));
        assert.instanceOf(failed, ObjectModelError);
        assert.deepStrictEqual([failed.reason._tag, comp.resolutionFactor], ['Refused', [2, 4]]);
    }).pipe(run);
});

it.effect('rejects a folder as a frame render target', () =>
    Effect.gen(function* () {
        const failed = yield* Effect.flip(render(requested('/project/item[2]'), WRITTEN));
        assert.instanceOf(failed, SearchError);
        assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Missing', 'CompItem']);
    }).pipe(hosted().run),
);

it.effect('selects a tool by name and reads the resulting tool rather than the previous tool', () => {
    const { app, run } = hosted();
    return Effect.gen(function* () {
        const available = yield* toolbar.listed;
        const initial = yield* toolbar.current;
        yield* toolbar.select('Tool_Arrow');
        const selected = yield* toolbar.current;
        const invalid = yield* Effect.flip(toolbar.select('Tool_Hand'));
        assert.deepStrictEqual(available, [
            { id: 'Tool_Pen', label: 'Tool_Pen' },
            { id: 'Tool_Arrow', label: 'Tool_Arrow' },
        ]);
        assert.deepStrictEqual([initial.id, selected.id, app.project.toolType, invalid.reason._tag], ['Tool_Pen', 'Tool_Arrow', 13, 'Missing']);
    }).pipe(run);
});
