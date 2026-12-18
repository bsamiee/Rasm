import { assert, describe, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { render } from '@rasm/photoshop/render';
import { Photoshop } from '@rasm/photoshop/scripting/application';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/fake-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const unsupported = (): never => {
    throw new Error('the image export owns file operations');
};
const FILE: Parameters<typeof render>[1] = {
    isEntry: true,
    isFile: true,
    isFolder: false,
    name: 'proof.png',
    nativePath: '/plugin/temp/proof.png',
    url: 'file:///plugin/temp/proof.png',
    get provider() {
        return unsupported();
    },
    get mode() {
        return unsupported();
    },
    copyTo: unsupported,
    moveTo: unsupported,
    delete: unsupported,
    getMetadata: unsupported,
    read: unsupported,
    write: unsupported,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const tree = (doc: InstanceType<typeof Host.Document>) => {
    const group = new Host.Layer(12, doc);
    const inner = new Host.Layer(27, doc, group);
    const target = new Host.Layer(63, doc, inner);
    Object.assign(target, { bounds: { left: 13, top: 21, right: 89, bottom: 134 } });
    const sibling = new Host.Layer(71, doc, inner);
    const uncle = new Host.Layer(88, doc, group);
    const outside = new Host.Layer(97, doc);
    Object.assign(doc, { layers: [group, outside] });
    group.layers = [inner, uncle];
    inner.layers = [target, sibling];
    return { group, inner, target, sibling, uncle, outside };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock<unknown>(import('adobe:photoshop'), async () => {
    const loaded = await import('#/fake-application');
    return loaded.Host.module;
});

describe('PNG render', () => {
    it.effect('isolates a nested layer in a temporary duplicate, preserves its ancestors, crops to its bounds and saves a PNG copy', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const source = tree(host.doc);
            const duplicate = new Host.Document(209);
            const copied = tree(duplicate);
            host.doc.duplicate.mockResolvedValue(duplicate);
            yield* render(yield* Host.requested('/document[@id=41]/layer[@id=63]'), FILE);
            assert.deepStrictEqual([copied.group.visible, copied.inner.visible, copied.target.visible, copied.sibling.visible, copied.uncle.visible, copied.outside.visible], [true, true, true, false, false, false]);
            assert.deepStrictEqual([source.group.visible, source.inner.visible, source.target.visible, source.sibling.visible, source.uncle.visible, source.outside.visible], [true, true, true, true, true, true]);
            assert.deepStrictEqual(duplicate.crop.mock.calls, [[{ left: 13, top: 21, right: 89, bottom: 134 }]]);
            assert.deepStrictEqual(duplicate.saveAs.png.mock.calls, [[FILE, undefined, true]]);
            assert.deepStrictEqual(host.context.hostControl.registerAutoCloseDocument.mock.calls, [[209]]);
            assert.strictEqual(duplicate.closeWithoutSaving.mock.calls.length, 0);
            assert.strictEqual(host.doc.saveAs.png.mock.calls.length, 0);
        }).pipe(Effect.provideServiceEffect(Photoshop, Photoshop.make)),
    );

    it.effect('exports an entire document without cropping or hiding layers', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const duplicate = new Host.Document(209);
            const copied = tree(duplicate);
            host.doc.duplicate.mockResolvedValue(duplicate);
            yield* render(yield* Host.requested('/document[@id=41]'), FILE);
            assert.deepStrictEqual([copied.group.visible, copied.inner.visible, copied.target.visible, copied.sibling.visible, copied.uncle.visible, copied.outside.visible], [true, true, true, true, true, true]);
            assert.strictEqual(duplicate.crop.mock.calls.length, 0);
            assert.deepStrictEqual(duplicate.saveAs.png.mock.calls, [[FILE, undefined, true]]);
        }).pipe(Effect.provideServiceEffect(Photoshop, Photoshop.make)),
    );

    it.effect('closes the duplicate without saving if auto-close registration fails and never exports it', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const duplicate = new Host.Document(209);
            host.doc.duplicate.mockResolvedValue(duplicate);
            host.context.hostControl.registerAutoCloseDocument.mockRejectedValue(new Error('no modal ownership'));
            const error = yield* Effect.flip(render(yield* Host.requested('/document[@id=41]'), FILE));
            assert.instanceOf(error, ObjectModelError);
            assert.deepStrictEqual([error.reason._tag, error.subject], ['Refused', 'registerAutoCloseDocument of document 209']);
            assert.strictEqual(duplicate.closeWithoutSaving.mock.calls.length, 1);
            assert.strictEqual(duplicate.saveAs.png.mock.calls.length, 0);
            assert.strictEqual(host.doc.closeWithoutSaving.mock.calls.length, 0);
        }).pipe(Effect.provideServiceEffect(Photoshop, Photoshop.make)),
    );
});
