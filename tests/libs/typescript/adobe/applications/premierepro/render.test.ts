import { assert, layer } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { render } from '@rasm/premierepro/render';
import { SearchError } from '@rasm/search/errors';
import { Effect } from 'effect';
import { FakePremierePro, premiereProTestLayer } from '#/fake-premiere-pro';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WRITTEN = { name: 'rendered.png', nativePath: '/plugin-temp/rendered.png' };

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(premiereProTestLayer, { buildPerTest: true })('render', (it) => {
    it.effect(
        'exports the frame at the player position, in the size of its sequence, to the written file',
        Effect.fnUntraced(function* () {
            const {
                Exporter,
                sequences: [, final],
            } = yield* FakePremierePro;
            yield* render(yield* Specifier.parse('/project/sequence[@guid="b2"]'), WRITTEN);
            assert.deepStrictEqual(Exporter.exportSequenceFrame.mock.calls, [[final, { seconds: 5 }, 'rendered.png', '/plugin-temp/', 1080, 1920]]);
        }),
    );

    it.effect(
        'refuses a project, which has no frame',
        Effect.fnUntraced(function* () {
            const { Exporter } = yield* FakePremierePro;
            const failed = yield* Effect.flip(render(yield* Specifier.parse('/project'), WRITTEN));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, Exporter.exportSequenceFrame.mock.calls], ['Missing', 'sequence', []]);
        }),
    );

    it.effect(
        'fails when the application answers that it exported nothing',
        Effect.fnUntraced(function* () {
            const { Exporter } = yield* FakePremierePro;
            Exporter.exportSequenceFrame.mockResolvedValue(false);
            const failed = yield* Effect.flip(render(yield* Specifier.parse('/project/sequence[0]'), WRITTEN));
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
        }),
    );
});
