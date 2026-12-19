import { assert, layer } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { render } from '@rasm/photoshop/render';
import { hostValue } from '@rasm/testing/adobe/host-value';
import { Effect } from 'effect';
import { FakePhotoshop, photoshopTestLayer } from '#/fake-photoshop';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WRITTEN = hostValue<Parameters<typeof render>[1]>({ isEntry: true, url: 'file:///plugin/temp/proof.png', nativePath: '/plugin/temp/proof.png' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const nest = ({ app }: FakePhotoshop['Service'], document: InstanceType<FakePhotoshop['Service']['app']['Document']>) => {
    const group = new app.Layer(12, document);
    const inner = new app.Layer(27, document, group);
    const target = new app.Layer(63, document, inner);
    const sibling = new app.Layer(71, document, inner);
    const uncle = new app.Layer(88, document, group);
    const outside = new app.Layer(97, document);
    Object.assign(target, { bounds: { left: 13, top: 21, right: 89, bottom: 134 } });
    Object.assign(group, { layers: [inner, uncle] });
    Object.assign(inner, { layers: [target, sibling] });
    Object.assign(document, { layers: [group, outside] });
    return [group, inner, target, sibling, uncle, outside] as const;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(photoshopTestLayer, { buildPerTest: true })('render', (it) => {
    it.effect.each([
        { target: '/document[@id=41]', visible: [true, true, true, true, true, true], crop: [] },
        { target: '/document[@id=41]/layer[@id=63]', visible: [true, true, true, false, false, false], crop: [[{ left: 13, top: 21, right: 89, bottom: 134 }]] },
    ])(
        'crops and isolates a nested layer in a PNG duplicate for $target, or keeps the whole document',
        Effect.fnUntraced(function* ({ target, visible, crop }) {
            const photoshop = yield* FakePhotoshop;
            const source = nest(photoshop, photoshop.document);
            const duplicate = new photoshop.app.Document(209);
            const copied = nest(photoshop, duplicate);
            photoshop.document.duplicate.mockResolvedValue(duplicate);
            yield* render(yield* Specifier.parse(target), WRITTEN);
            assert.deepStrictEqual(
                copied.map((item) => item.visible),
                visible,
            );
            assert.isTrue(source.every((item) => item.visible));
            assert.deepStrictEqual<readonly unknown[]>(duplicate.crop.mock.calls, crop);
            assert.deepStrictEqual(duplicate.saveAs.png.mock.calls, [[WRITTEN, undefined, true]]);
            assert.deepStrictEqual(photoshop.context.hostControl.registerAutoCloseDocument.mock.calls, [[duplicate.id]]);
            assert.isEmpty(photoshop.document.saveAs.png.mock.calls);
        }),
    );

    it.effect(
        'closes the duplicate unsaved and saves nothing when Photoshop refuses to close it with the modal scope',
        Effect.fnUntraced(function* () {
            const photoshop = yield* FakePhotoshop;
            const duplicate = new photoshop.app.Document(209);
            photoshop.document.duplicate.mockResolvedValue(duplicate);
            photoshop.context.hostControl.registerAutoCloseDocument.mockRejectedValue(new Error('no modal ownership'));
            const failed = yield* Effect.flip(render(yield* Specifier.parse('/document[@id=41]'), WRITTEN));
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
            assert.strictEqual(duplicate.closeWithoutSaving.mock.calls.length, 1);
            assert.isEmpty(duplicate.saveAs.png.mock.calls);
            assert.isEmpty(photoshop.document.closeWithoutSaving.mock.calls);
        }),
    );
});
