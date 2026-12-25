import '@rasm/web-motion/styles/motion.css';
import '@rasm/web-motion/styles/navigation.css';
import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Array, Effect, Record } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const address = (text: string) =>
    Effect.acquireRelease(
        Effect.sync(() => {
            const rules = Array.fromIterable(document.styleSheets).flatMap((sheet) => Array.fromIterable(sheet.cssRules).map(({ cssText }) => cssText));
            const slow = MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier('10 minutes', [0.4, 0, 0.6, 1])) }).toCss();
            return URL.createObjectURL(new Blob([`<!doctype html><style>${[...rules, slow].join('\n')}</style><main>${text}</main>`], { type: 'text/html' }));
        }),
        (url) => Effect.sync(() => URL.revokeObjectURL(url)),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'carries one page over into the next where a site loads each anew',
    Effect.fnUntraced(function* () {
        const section = yield* address('Section');
        const frame = yield* attachElement('iframe', { src: yield* address('Plan') });
        const shows = (text: string) => Effect.promise(() => vi.waitUntil(() => frame.contentDocument?.querySelector('main')?.textContent === text));
        yield* shows('Plan');
        frame.contentWindow?.location.assign(section);
        yield* shows('Section');
        const carried = (picture: 'old' | 'new') => (frame.contentDocument?.getAnimations() ?? []).some(({ effect }) => effect !== null && 'pseudoElement' in effect && effect.pseudoElement === `::view-transition-${picture}(root)`);

        yield* Effect.promise(() => expect.poll(() => [carried('old'), carried('new')]).toEqual([true, true]));
    }),
);
