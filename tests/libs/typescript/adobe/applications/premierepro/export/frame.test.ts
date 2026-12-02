import { assert, it } from '@effect/vitest';
import { HostError } from '@rasm/object-model/host-object';
import { render } from '@rasm/premierepro/export/frame';
import { Unmatched } from '@rasm/search/unmatched';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { FRAME, hosted, requested, WRITTEN } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock(import('adobe:uxp'), () => ({}));
vi.mock(import('adobe:fs'), () => ({}));

it.effect('exports the frame at the player position into the folder of the written file by its name, at the sequence frame size', () => {
    const host = hosted(true);
    return host.run(
        Effect.gen(function* () {
            yield* render(yield* requested('/project/sequence[@guid="a1"]'), WRITTEN);
            assert.deepStrictEqual(host.exportSequenceFrame.mock.calls, [[host.sequences[0], { seconds: 2 }, 'rendered.png', '/private/var/folders/plugin-temp/', FRAME.width, FRAME.height]]);
        }),
    );
});

it.effect('refuses a project target, as Premiere exports frames from a sequence alone', () =>
    hosted(true).run(
        Effect.gen(function* () {
            const failed = yield* Effect.flip(render(yield* requested('/project'), WRITTEN));
            assert.instanceOf(failed, Unmatched);
            assert.strictEqual(failed.subject, 'sequence');
        }),
    ),
);

it.effect('fails a render whose export answers false, as Premiere returns a refused export as a value', () =>
    hosted(false).run(
        Effect.gen(function* () {
            const failed = yield* Effect.flip(render(yield* requested('/project/sequence[0]'), WRITTEN));
            assert.instanceOf(failed, HostError);
            assert.strictEqual(failed.reason._tag, 'Refused');
        }),
    ),
);
