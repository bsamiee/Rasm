import { Specifier } from '@rasm/object-model/specifier';
import { hostRequire } from '@rasm/testing/adobe/host-require';
import { Effect, Function, Record } from 'effect';
import { vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

class ImageCaptureOptions {
    readonly options: object;

    constructor(options: object) {
        this.options = options;
    }
}

class Document {
    readonly typename = 'Document';
    readonly fullName: string;
    readonly artboards: ArrayLike<{ readonly artboardRect: readonly number[] }>;
    readonly layers: ArrayLike<{ readonly name: string }>;
    readonly pageItems: ArrayLike<{ readonly uuid: string; readonly visibleBounds: readonly number[]; readonly parentDocument: Document }>;
    readonly #items: readonly { readonly uuid: string; readonly visibleBounds: readonly number[]; readonly parentDocument: Document }[];
    readonly imageCapture = vi.fn<(...args: readonly unknown[]) => void>();

    constructor({ name, artboardRect, visibleBounds, uuid }: { readonly name: string; readonly artboardRect: readonly number[]; readonly visibleBounds: readonly number[]; readonly uuid: string }) {
        this.fullName = name;
        this.artboards = collection([{ artboardRect: [0, 100, 100, 0] }, { artboardRect }]);
        this.layers = collection([{ name: 'Background' }, { name: 'Ink' }]);
        this.#items = [{ uuid, visibleBounds, parentDocument: this }];
        this.pageItems = collection(this.#items);
    }

    getPageItemFromUuid(uuid: string) {
        return this.#items.find((item) => item.uuid === uuid);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const collection = <T extends object>(items: readonly T[]): ArrayLike<T> => ({ ...Record.fromIterableWith(items.entries(), ([index, item]) => [String(index), item]), length: items.length });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Host = {
    ImageCaptureOptions,
    requested: Specifier.parse,
    hosted: () =>
        Effect.sync(() => {
            const documents = [new Document({ name: '/art/A.ai', artboardRect: [11, 230, 510, 25], visibleBounds: [51, 180, 170, 40], uuid: 'item-a' }), new Document({ name: '/art/B.ai', artboardRect: [5, 700, 640, 33], visibleBounds: [-20, 65, 25, -10], uuid: 'item-b' })] as const;
            const app = {
                name: 'Adobe Illustrator',
                path: '/Applications/Illustrator',
                userInteractionLevel: 'interactive',
                selectedTool: 'Adobe Select Tool',
                documents: collection(documents),
                foreign: { artboardRect: [2, 100, 60, 1] },
                getSelectedToolName() {
                    return this.selectedTool;
                },
                selectTool: Function.constVoid,
            };
            vi.stubGlobal('require', hostRequire({ illustrator: { app } }));
            vi.stubGlobal('UserInteractionLevel', { DONTDISPLAYALERTS: 'silent' });
            vi.stubGlobal('ImageCaptureOptions', ImageCaptureOptions);
            return { app, documents };
        }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
