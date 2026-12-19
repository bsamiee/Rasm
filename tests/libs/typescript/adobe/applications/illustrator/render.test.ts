import { assert, layer } from '@effect/vitest';
import { render } from '@rasm/illustrator/render';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { hostValue } from '@rasm/testing/adobe/host-value';
import type { File } from 'adobe:uxp';
import { Array, Effect, Option } from 'effect';
import { FakeIllustrator, illustratorTestLayer } from '#/fake-illustrator';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WRITTEN = hostValue<File>({ nativePath: '/tmp/preview.png' });

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(illustratorTestLayer, { buildPerTest: true })('render', (it) => {
    it.effect.each([
        { target: '/document[0]/artboard[1]', captured: ['/art/A.ai', [11, 230, 510, 25]] },
        { target: '/document[1]/pageItem[@uuid="item-b"]', captured: ['/art/B.ai', [-20, 65, 25, -10]] },
    ])(
        'captures the bounds of $target from its document into the file',
        Effect.fnUntraced(function* ({ target, captured }) {
            const { documents } = yield* FakeIllustrator;
            yield* render(yield* Specifier.parse(target), WRITTEN);
            const captures = Array.flatMap(documents, ({ fullName, imageCapture }) => imageCapture.mock.calls.map(([file, bounds, options]) => ({ file, captured: [fullName, bounds], options })));
            assert.deepStrictEqual(captures, [{ file: WRITTEN, captured, options: { resolution: 72, transparency: true, antiAliasing: true } }]);
        }),
    );

    it.effect(
        'refuses a document, which has no bounds of its own',
        Effect.fnUntraced(function* () {
            const { documents } = yield* FakeIllustrator;
            const target = yield* Specifier.parse('/document[0]');
            const failed = yield* Effect.flip(render(target, WRITTEN));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.query], ['Missing', Option.some(target.path)]);
            assert.deepStrictEqual(
                documents.flatMap(({ imageCapture }) => imageCapture.mock.calls),
                [],
            );
        }),
    );
});
