import { Photoshop } from '@rasm/photoshop/application';
import { Layer } from 'effect';
import { conformance } from '#/conformance';
import { FakePhotoshop } from '#/fake-photoshop';

// --- [TESTS] ---------------------------------------------------------------------------

conformance.onDouble(Layer.effect(Photoshop, Photoshop.make).pipe(Layer.provideMerge(Layer.effect(FakePhotoshop, FakePhotoshop.make))), {
    execute: Photoshop.execute,
    state: FakePhotoshop.useSync(({ app, document }) => {
        const group = new app.Layer(12, document);
        const layer = new app.Layer(27, document, group);
        Object.assign(group, { layers: [layer] });
        Object.assign(document, { layers: [group] });
        return { document: document.id, group: group.id, layer: layer.id };
    }),
});
