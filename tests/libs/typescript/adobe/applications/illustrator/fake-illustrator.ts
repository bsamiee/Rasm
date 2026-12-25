import { layer } from '@effect/vitest';
import { Illustrator } from '@rasm/illustrator/application';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import { Context, Effect, Layer } from 'effect';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

class Document {
    readonly fullName: string;
    readonly artboards: readonly { readonly artboardRect: readonly number[] }[];
    readonly layers = [
        { typename: 'Layer', name: 'Background' },
        { typename: 'Layer', name: 'Ink' },
    ];
    readonly pageItems: readonly { readonly uuid: string; readonly visibleBounds: readonly number[]; readonly parentDocument: Document }[];
    readonly visibleBounds: readonly number[];
    readonly imageCapture = vi.fn((file: object, [left = 0, top = 0, right = 0, bottom = 0]: readonly number[], { resolution, matteColor: { red = 0, green = 0, blue = 0 } = {} }: { readonly resolution: number; readonly matteColor?: Partial<Record<'red' | 'green' | 'blue', number>> }) => {
        const picture = new DataView(new ArrayBuffer(27));
        picture.setUint32(16, ((right - left) * resolution) / 72);
        picture.setUint32(20, ((top - bottom) * resolution) / 72);
        [red, green, blue].forEach((channel, index) => {
            picture.setUint8(24 + index, channel);
        });
        Object.assign(file, { read: () => Promise.resolve(picture.buffer) });
    });

    constructor(fullName: string, artboardRect: readonly number[], item: Pick<Document['pageItems'][number], 'uuid' | 'visibleBounds'>) {
        this.fullName = fullName;
        this.artboards = [{ artboardRect: [0, 100, 100, 0] }, { artboardRect }];
        this.pageItems = [{ ...item, parentDocument: this }];
        this.visibleBounds = item.visibleBounds;
    }

    getPageItemFromUuid(uuid: string) {
        return this.pageItems.find((item) => item.uuid === uuid);
    }
}

class FakeIllustrator extends Context.Service<FakeIllustrator>()('@rasm/test-illustrator/fake-illustrator/FakeIllustrator', {
    make: Effect.sync(() => {
        const documents = [new Document('/art/A.ai', [11, 230, 510, 25], { uuid: 'item-a', visibleBounds: [51, 180, 170, 40] }), new Document('/art/B.ai', [5, 700, 640, 33], { uuid: 'item-b', visibleBounds: [-20, 65, 25, -10] })] as const;
        const app = {
            name: 'Adobe Illustrator',
            path: '/Applications/Illustrator',
            userInteractionLevel: 'interactive',
            selectedTool: 'Adobe Select Tool',
            documents,
            getSelectedToolName() {
                return this.selectedTool;
            },
            selectTool(name: string) {
                this.selectedTool = name;
            },
        };
        const storage = { formats: { binary: 'binary' }, localFileSystem: { getTemporaryFolder: () => Promise.resolve({ createFile: (name: string) => Promise.resolve({ name, delete: () => Promise.resolve() }) }) } };
        vi.stubGlobal('require', fakeRequire({ illustrator: { app }, uxp: { storage } }));
        vi.stubGlobal('UserInteractionLevel', { DONTDISPLAYALERTS: 'silent' });
        vi.stubGlobal('ImageCaptureOptions', Object);
        vi.stubGlobal('RGBColor', Object);
        return { app, documents };
    }),
}) {
    static readonly layer: Layer.Layer<Illustrator | FakeIllustrator, Layer.Error<typeof Illustrator.layer>> = Illustrator.layer.pipe(Layer.provideMerge(Layer.merge(Layer.effect(this, this.make), fakeUxpHost)));
    static readonly suite = layer(this.layer, { buildPerTest: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeIllustrator };
