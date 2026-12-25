import { Photoshop } from '@rasm/photoshop/application';
import { photoshop } from '@rasm/testing-adobe/contracts/photoshop';
import { Layer } from 'effect';
import { FakePhotoshop } from '#/fake-photoshop';

// --- [TESTS] ---------------------------------------------------------------------------

photoshop.onDouble(Photoshop.layer.pipe(Layer.provideMerge(FakePhotoshop.layer)), {
    execute: Photoshop.execute,
    state: FakePhotoshop.useSync(({ app, document }) => {
        const group = new app.Layer(12, document);
        const layer = new app.Layer(27, document, group);
        Object.assign(group, { layers: [layer] });
        Object.assign(document, { layers: [group] });
        return { document: document.id, group: group.id, layer: layer.id };
    }),
});
