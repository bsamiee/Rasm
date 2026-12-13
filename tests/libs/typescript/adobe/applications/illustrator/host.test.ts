import { assert, describe, it } from '@effect/vitest';
import { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { render } from '@rasm/illustrator/render';
import { AlertSuppression } from '@rasm/illustrator/scripting/alert-suppression.es5';
import { Illustrator } from '@rasm/illustrator/scripting/application';
import { toolbar } from '@rasm/illustrator/workspace/toolbar';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { Array, Effect, Function, Option, Record, Schema } from 'effect';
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

const requested = Specifier.parse;

const hosted = Effect.fnUntraced(function* () {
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
    yield* UxpHostFixture.stubHostRequire({ illustrator: { app } }, { UserInteractionLevel: { DONTDISPLAYALERTS: 'silent' }, ImageCaptureOptions });
    return { app, documents };
});

const unsupported = (): never => {
    throw new Error('imageCapture must receive the file, not use its storage provider');
};

const written: Parameters<typeof render>[1] = {
    name: 'preview.png',
    nativePath: '/tmp/preview.png',
    url: 'file:///tmp/preview.png',
    isEntry: true,
    isFile: true,
    isFolder: false,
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

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Illustrator, () => {
    it.effect(
        'resolves documents by path, their artboards and layers by index, and page items by UUID',
        Effect.fnUntraced(function* () {
            const {
                documents: [first, second],
            } = yield* hosted();
            yield* Illustrator.use(({ containment }) =>
                Effect.gen(function* () {
                    const targets = [
                        { path: '/document[@fullName="/art/B.ai"]', found: second },
                        { path: '/document[0]/artboard[1]', found: first.artboards[1] },
                        { path: '/document[1]/layer[1]', found: second.layers[1] },
                        { path: '/document[1]/pageItem[@uuid="item-b"]', found: second.pageItems[0] },
                    ];
                    yield* Effect.forEach(
                        targets,
                        Effect.fnUntraced(function* ({ path, found }) {
                            assert.strictEqual(yield* containment.resolve(yield* requested(path)), found);
                        }),
                        { discard: true },
                    );
                    const pageItem = yield* containment.resolve(yield* requested('/document[1]/pageItem[@uuid="item-b"]'));
                    const reference = containment.reference(pageItem);
                    assert.strictEqual(Option.map(reference, (held) => held.specifier).pipe(Option.getOrThrow), '/document[@fullName="/art/B.ai"]/pageItem[@uuid="item-b"]');
                }),
            ).pipe(Effect.provideServiceEffect(Illustrator, Illustrator.make));
        }),
    );

    it.effect(
        'does not resolve a page item through a document it is not in',
        Effect.fnUntraced(function* () {
            yield* hosted();
            const target = '/document[0]/pageItem[@uuid="item-b"]';
            const specifier = yield* requested(target);
            const error = yield* Effect.flip(Illustrator.use(({ containment }) => containment.resolve(specifier)).pipe(Effect.provideServiceEffect(Illustrator, Illustrator.make)));
            assert.instanceOf(error, SearchError);
            assert.deepStrictEqual([error.reason._tag, error.subject, error.query], ['Missing', 'pageItem', Option.some(target)]);
        }),
    );
});

describe(render, () => {
    it.effect.each([
        { target: '/document[0]/artboard[1]', document: 0, bounds: [11, 230, 510, 25] },
        { target: '/document[1]/pageItem[@uuid="item-b"]', document: 1, bounds: [-20, 65, 25, -10] },
    ])(
        'captures $target into the requested file at its exact bounds',
        Effect.fnUntraced(function* ({ target, document, bounds }) {
            const { documents } = yield* hosted();
            yield* render(yield* requested(target), written).pipe(Effect.provideServiceEffect(Illustrator, Illustrator.make));
            const captures = Array.flatMap(documents, (owner) => owner.imageCapture.mock.calls.map((call) => ({ owner, call })));
            assert.deepStrictEqual(captures, [{ owner: documents[document], call: [written, bounds, new ImageCaptureOptions({ resolution: 72, transparency: true, antiAliasing: true })] }]);
        }),
    );

    it.effect.each(['/document[0]', '/foreign'])(
        'refuses capture of non-bounded or non-document target %s',
        Effect.fnUntraced(function* (target) {
            const { documents } = yield* hosted();
            const error = yield* Effect.flip(render(yield* requested(target), written).pipe(Effect.provideServiceEffect(Illustrator, Illustrator.make)));
            assert.instanceOf(error, SearchError);
            assert.deepStrictEqual([error.reason._tag, error.subject, error.query], ['Missing', 'document, artboard, or page item', Option.some(target)]);
            assert.deepStrictEqual(
                documents.map((owner) => owner.imageCapture.mock.calls),
                [[], []],
            );
        }),
    );
});

describe('Illustrator toolbar', () => {
    it.effect(
        'rejects an empty current tool from the host',
        Effect.fnUntraced(function* () {
            const { app } = yield* hosted();
            app.selectedTool = '';
            const error = yield* Effect.flip(toolbar.current.pipe(Effect.provideServiceEffect(Illustrator, Illustrator.make)));
            assert.instanceOf(error, Schema.SchemaError);
        }),
    );
});

describe('ExtendScript alert suppression', () => {
    it.effect(
        'suppresses alerts only while its body runs, and after the body throws',
        Effect.fnUntraced(function* () {
            const source = `
            var target = { app: { userInteractionLevel: "interactive" }, UserInteractionLevel: { DONTDISPLAYALERTS: "silent" } };
            var during, outcome;
            try {
                (${AlertSuppression.around})(target, function () {
                    during = target.app.userInteractionLevel;
                    throw new Error("body failed");
                }, host);
            } catch (error) { outcome = error.message; }
            ({ during: during, outcome: outcome, after: target.app.userInteractionLevel });
        `;
            const { result } = yield* UxpHostFixture.runVmDecoded(source, Schema.Struct({ during: Schema.String, outcome: Schema.String, after: Schema.String }), { sandbox: { host: ExtendScriptHost }, es5: true });
            assert.deepStrictEqual(result, { during: 'silent', outcome: 'body failed', after: 'interactive' });
        }),
    );
});
