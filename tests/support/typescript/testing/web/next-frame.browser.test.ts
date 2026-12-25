import { it } from '@effect/vitest';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { nextFrame } from '#/web/next-frame';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('draws a frame while a case holds the clock of its page', () =>
    Effect.acquireUseRelease(
        Effect.sync(() => vi.useFakeTimers()),
        () => nextFrame,
        () => Effect.sync(() => vi.useRealTimers()),
    ),
);
