import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const frame = Effect.callback<void>((resume) => {
    const id = requestAnimationFrame(() => resume(Effect.void));
    return Effect.sync(() => cancelAnimationFrame(id));
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reports a contrast error in a dialog that stays transparent for 30 frames before it fades in',
    Effect.fnUntraced(function* () {
        const dialog = yield* attachElement('dialog', { ariaLabel: 'Remove sheet?', open: true, textContent: 'This cannot be undone' });
        dialog.setAttribute('style', 'background: white; color: silver; opacity: 0; transition: opacity 200ms');
        dialog.toggleAttribute('data-starting-style', true);
        yield* frame.pipe(
            Effect.repeat({ times: 29 }),
            Effect.andThen(
                Effect.sync(() => {
                    dialog.toggleAttribute('data-starting-style', false);
                    dialog.style.setProperty('opacity', '1');
                }),
            ),
            Effect.forkChild,
        );

        const found = yield* Effect.promise(() => scanAccessibility(dialog));

        expect(found.map(({ rule, outcome }) => ({ rule, outcome }))).toStrictEqual([{ rule: 'color-contrast', outcome: 'violations' }]);
    }),
);

it.live(
    'reports text half covered by another element as undecided',
    Effect.fnUntraced(function* () {
        const page = yield* attachElement('main');
        page.innerHTML = '<div style="position: relative; inline-size: max-content; background: white; color: black"><p style="margin: 0">Harbour Library</p><i style="position: absolute; inset-block: 0; inset-inline: 40% 0; background: navy"></i></div>';

        const found = yield* Effect.promise(() => scanAccessibility(page));

        expect(found.map(({ rule, outcome }) => ({ rule, outcome }))).toStrictEqual([{ rule: 'color-contrast', outcome: 'incomplete' }]);
    }),
);
