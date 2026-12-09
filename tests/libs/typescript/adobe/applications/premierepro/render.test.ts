import { assert, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { render } from '@rasm/premierepro/render';
import { SearchError } from '@rasm/search/errors';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { Fixture } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock(import('adobe:uxp'), () => ({}));
vi.mock(import('adobe:fs'), () => ({}));

it.effect('exports the frame at the player position into the folder of the written file by its name, at the sequence frame size', () => {
    const host = Fixture.hosted(true);
    return host.run(
        Effect.gen(function* () {
            yield* render(yield* Fixture.requested('/project/sequence[@guid="a1"]'), Fixture.WRITTEN);
            assert.deepStrictEqual(host.exportSequenceFrame.mock.calls, [[host.sequences[0], { seconds: 2 }, 'rendered.png', '/private/var/folders/plugin-temp/', Fixture.FRAME.width, Fixture.FRAME.height]]);
        }),
    );
});

it.effect('refuses a project target', () =>
    Fixture.hosted(true).run(
        Effect.gen(function* () {
            const failed = yield* Effect.flip(render(yield* Fixture.requested('/project'), Fixture.WRITTEN));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Missing', 'sequence']);
        }),
    ),
);

it.effect('fails a render whose export answers false', () =>
    Fixture.hosted(false).run(
        Effect.gen(function* () {
            const failed = yield* Effect.flip(render(yield* Fixture.requested('/project/sequence[0]'), Fixture.WRITTEN));
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
        }),
    ),
);
