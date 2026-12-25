import { Photoshop } from '@rasm/photoshop/application';
import { photoshop } from '@rasm/testing-adobe/contracts/photoshop';
import { Layer } from 'effect';
import { FakePhotoshop } from '#/fake-photoshop';

// --- [TESTS] ---------------------------------------------------------------------------

photoshop.onDouble(Layer.effect(Photoshop, Photoshop.make).pipe(Layer.provideMerge(Layer.effect(FakePhotoshop, FakePhotoshop.make))), {
    execute: Photoshop.execute,
    state: FakePhotoshop.useSync(({ app, document }) => {
        const group = new app.Layer(12, document);
        const layer = new app.Layer(27, document, group);
        Object.assign(group, { layers: [layer] });
        Object.assign(document, { layers: [group] });
        return { document: document.id, group: group.id, layer: layer.id };
    }),
});
