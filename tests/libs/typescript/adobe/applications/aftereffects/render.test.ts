import { assert, it } from '@effect/vitest';
import { render } from '@rasm/aftereffects/render';
import { SearchError } from '@rasm/search/errors';
import { Effect } from 'effect';
import { Host } from '#/fake-application';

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

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('waits for a full-resolution frame before restoring the original preview resolution', () => {
    const { comp, run } = Host.hosted();
    return Effect.gen(function* () {
        yield* render(Host.requested('/project/item[0]'), WRITTEN);
        assert.deepStrictEqual(comp.saveFrameToPng.mock.calls, [[7.5, '/plugin/frame.png']]);
        assert.deepStrictEqual(comp.wait.mock.results, [{ type: 'return', value: [1, 1] }]);
        assert.deepStrictEqual(comp.resolutionFactor, [2, 4]);
    }).pipe(run);
});

it.effect('rejects a folder as a frame render target', () =>
    Effect.gen(function* () {
        const failed = yield* Effect.flip(render(Host.requested('/project/item[2]'), WRITTEN));
        assert.instanceOf(failed, SearchError);
        assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Missing', 'CompItem']);
    }).pipe(Host.hosted().run),
);
