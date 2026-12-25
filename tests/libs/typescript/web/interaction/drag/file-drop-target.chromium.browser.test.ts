import { it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, server } from 'vitest/browser';
import { FileDropTargetCases } from '#/drag/file-drop-target.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reads a dropped folder to any depth, each file with its path',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(FileDropTargetCases.folders);
        const { over, drop } = DeviceInput.files(page.getByTestId('intake'), [`${server.config.root}/scrubbing`, `${server.config.root}/package.json`]);
        yield* over;
        yield* reads('Over', /files$/v);
        yield* drop;
        yield* reads('Taken', 'scrubbing/numeric-scale.test.ts scrubbing/scrub.browser.test.ts scrubbing/scrub.cases.ts');
        yield* reads('Left out', 'package.json');
    }),
);
