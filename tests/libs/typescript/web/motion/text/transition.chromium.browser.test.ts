import { assert, it } from '@effect/vitest';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { motion } from '#/mount.browser';
import { TextTransitionCases } from '#/text/transition.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'shows the plain text once forced colors begin, which paint every highlight as a selection',
    Effect.fnUntraced(function* () {
        yield* motion.standard(TextTransitionCases.replaced);
        const status = page.getByRole('status').element();
        const next = Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Next' })));
        yield* next;
        yield* Effect.promise(() => vi.waitUntil(() => status.getAnimations({ subtree: true }).length > 0));
        status.getAnimations({ subtree: true }).forEach((animation) => {
            animation.pause();
        });
        yield* emulateMedia({ forcedColors: 'active' });
        yield* Effect.promise(() => vi.waitUntil(() => status.innerHTML === 'Sent'));
        yield* next;
        yield* Effect.promise(() => vi.waitUntil(() => status.innerHTML === 'Draft'));

        assert.strictEqual(CSS.highlights.get('moving-text')?.size, 0);
    }),
);
