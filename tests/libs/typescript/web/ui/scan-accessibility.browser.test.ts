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
    'reports the contrast error alone once a nested shadow root has drawn its late text and ended the fade of the text beside it',
    Effect.fnUntraced(function* () {
        const page = yield* attachElement('main');
        page.setHTMLUnsafe(
            '<div><template shadowrootmode="open"><div><template shadowrootmode="open"><style>[data-starting-style] { opacity: 0 }</style><section style="background: white"><p style="color: black">Harbour Library</p><p data-starting-style style="color: silver">Timber Joints</p></section></template></div></template></div>',
        );
        const [fading, late] = page.querySelector('div')?.shadowRoot?.querySelector('div')?.shadowRoot?.querySelectorAll('p') ?? [];
        fading?.animate({ opacity: [0, 1] }, { delay: -30_000, duration: 60_000 });
        yield* frame.pipe(Effect.repeat({ times: 29 }), Effect.andThen(Effect.sync(() => late?.toggleAttribute('data-starting-style', false))), Effect.forkChild);

        const found = yield* Effect.promise(() => scanAccessibility(page));

        expect(found.map(({ rule, outcome, reasons }) => ({ rule, outcome, reasons }))).toStrictEqual([{ rule: 'color-contrast', outcome: 'violations', reasons: [expect.stringContaining('foreground color: #c0c0c0')] }]);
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
