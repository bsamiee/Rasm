import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/portfolio/site/theme.css';
import { describe, expect, it } from '@effect/vitest';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page, userEvent } from 'vitest/browser';

// --- [OPERATIONS] ----------------------------------------------------------------------

const mountCase = Effect.fnUntraced(function* <C extends (typeof SiteCases)[keyof typeof SiteCases]>(target: C) {
    const container = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const element = document.createElement('div');
            document.body.append(element);
            return element;
        }),
        (element) =>
            Effect.sync(() => {
                element.remove();
            }),
    );
    yield* BrowserCase.mount(target, container);
    return container;
});

const setDesktopViewport = () => Effect.promise(() => page.viewport(1280, 900));

const clickLocator = (target: ReturnType<typeof page.getByRole>) => Effect.promise(() => userEvent.click(target));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Site browser accessibility and interactions', () => {
    it.effect('passes axe-core WCAG 2.2 AA on visitor, signed-in, empty, and stored blanks cases', () => Effect.forEach([SiteCases.visitor, SiteCases.signedIn, SiteCases.empty, SiteCases.storedBlanks], (item) => mountCase(item).pipe(Effect.flatMap(Accessibility.assert), Effect.scoped), { discard: true }));

    it.effect('sets visitor head metadata and updates active index link on navigation', () =>
        Effect.scoped(
            Effect.gen(function* () {
                yield* setDesktopViewport();
                yield* mountCase(SiteCases.visitor);
                yield* Effect.promise(() => expect.poll(() => document.title).toBe('Studio Rasm · Architecture'));

                expect(Array.from(document.head.querySelectorAll('meta[name="description"]'), (node) => node.getAttribute('content'))).toContain('Housing, civic buildings, and studies of timber construction.');

                yield* clickLocator(page.getByRole('link', { name: 'Timber Joints' }));
                yield* Effect.promise(() => expect.poll(() => document.querySelector('a[aria-current="location"]')?.textContent).toBe('Timber Joints'));
            }),
        ),
    );

    it.effect('supports carousel toolbar overview and advancing slides', () =>
        Effect.scoped(
            Effect.gen(function* () {
                yield* setDesktopViewport();
                yield* mountCase(SiteCases.carouselControls);
                const sheet = page.getByRole('dialog', { name: 'Contact sheet' });
                yield* clickLocator(page.getByRole('button', { name: 'Overview' }));
                yield* Effect.promise(() => expect.element(sheet).toBeVisible());
                yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
                yield* Effect.promise(() => expect.element(sheet).not.toBeInTheDocument());
                const next = page.getByRole('button', { name: 'Next slide' });
                yield* clickLocator(next);
                yield* Effect.promise(() => expect.poll(() => next.element().hasAttribute('disabled') || next.element().getAttribute('aria-disabled') === 'true').toBe(true));
            }),
        ),
    );
});
