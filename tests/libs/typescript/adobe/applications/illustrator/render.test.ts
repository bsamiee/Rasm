import { assert, describe, it } from '@effect/vitest';
import { render } from '@rasm/illustrator/render';
import { Illustrator } from '@rasm/illustrator/scripting/application';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Option } from 'effect';
import { Host } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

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

describe(render, () => {
    it.effect.each([
        { target: '/document[0]/artboard[1]', document: 0, bounds: [11, 230, 510, 25] },
        { target: '/document[1]/pageItem[@uuid="item-b"]', document: 1, bounds: [-20, 65, 25, -10] },
    ])(
        'captures $target into the requested file at its exact bounds',
        Effect.fnUntraced(function* ({ target, document, bounds }) {
            const { documents } = yield* Host.hosted();
            yield* render(yield* Host.requested(target), written).pipe(Effect.provideServiceEffect(Illustrator, Illustrator.make));
            const captures = Array.flatMap(documents, (owner) => owner.imageCapture.mock.calls.map((call) => ({ owner, call })));
            assert.deepStrictEqual(captures, [{ owner: documents[document], call: [written, bounds, new Host.ImageCaptureOptions({ resolution: 72, transparency: true, antiAliasing: true })] }]);
        }),
    );

    it.effect.each(['/document[0]', '/foreign'])(
        'refuses capture of non-bounded or non-document target %s',
        Effect.fnUntraced(function* (target) {
            const { documents } = yield* Host.hosted();
            const error = yield* Effect.flip(render(yield* Host.requested(target), written).pipe(Effect.provideServiceEffect(Illustrator, Illustrator.make)));
            assert.instanceOf(error, SearchError);
            assert.deepStrictEqual([error.reason._tag, error.subject, error.query], ['Missing', 'document, artboard, or page item', Option.some(target)]);
            assert.deepStrictEqual(
                documents.map((owner) => owner.imageCapture.mock.calls),
                [[], []],
            );
        }),
    );
});
