import { it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, server } from 'vitest/browser';
import { ExternalDropCases } from '#/drag/external.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reads a dropped folder to any depth, each file with its path',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ExternalDropCases.folders);
        const { over, drop } = DeviceInput.dragFiles(page.getByTestId('intake'), [`${server.config.root}/scrubbing`, `${server.config.root}/package.json`]);
        yield* over;
        yield* expectStatus('Over', /files$/v);
        yield* drop;
        yield* expectStatus('Taken', 'scrubbing/numeric-scale.test.ts scrubbing/scrub.browser.test.ts scrubbing/scrub.cases.ts');
        yield* expectStatus('Left out', 'package.json');
    }),
);
