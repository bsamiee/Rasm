import { Photoshop } from '@rasm/photoshop/application';
import { photoshopContract } from '@rasm/testing-adobe/contracts/photoshop';
import { FakePhotoshop } from '#/fake-photoshop';

// --- [TESTS] ---------------------------------------------------------------------------

photoshopContract.onFake(FakePhotoshop.layer, {
    execute: Photoshop.execute,
    state: FakePhotoshop.useSync(({ add, app }) => {
        const document = add(52);
        const group = new app.Layer(12, document);
        return { background: document.backgroundLayer?.id ?? 0, document: document.id, group: group.id, layer: new app.Layer(27, document, group).id };
    }),
});
