import '#/site/theme.css';
import { describe, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/web-ui/testing/axe';
import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page, userEvent } from 'vitest/browser';
import { SiteCases } from '#/site/site.cases';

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

const readMetaDescriptions = () => Array.from(document.head.querySelectorAll('meta[name="description"]'), (node) => node.getAttribute('content'));

const pollTitle = (expected: string) => Effect.promise(() => expect.poll(() => document.title).toBe(expected));

const pollActiveLink = (expected: string) => Effect.promise(() => expect.poll(() => document.querySelector('a[aria-current="location"]')?.textContent).toBe(expected));

const clickLocator = (target: ReturnType<typeof page.getByRole>) => Effect.promise(() => userEvent.click(target));

const pressKey = (keys: string) => Effect.promise(() => userEvent.keyboard(keys));

const expectVisible = (target: ReturnType<typeof page.getByRole>) => Effect.promise(() => expect.element(target).toBeVisible());

const pollDisabled = (target: ReturnType<typeof page.getByRole>) => Effect.promise(() => expect.poll(() => target.element().hasAttribute('disabled') || target.element().getAttribute('aria-disabled') === 'true').toBe(true));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Site browser accessibility and interactions', () => {
    it.effect('passes axe-core WCAG 2.2 AA on visitor, signed-in, empty, and stored blanks cases', () =>
        Effect.scoped(
            Effect.gen(function* () {
                for (const item of [SiteCases.visitor, SiteCases.signedIn, SiteCases.empty, SiteCases.storedBlanks]) {
                    const container = yield* mountCase(item);
                    yield* Accessibility.assertAccessible(container);
                    container.remove();
                }
            }),
        ),
    );

    it.effect('sets visitor head metadata and updates active index link on navigation', () =>
        Effect.scoped(
            Effect.gen(function* () {
                yield* setDesktopViewport();
                yield* mountCase(SiteCases.visitor);
                yield* pollTitle('Studio Rasm · Architecture');

                expect(readMetaDescriptions()).toContain('Housing, civic buildings, and studies of timber construction.');

                yield* clickLocator(page.getByRole('link', { name: 'Timber Joints' }));
                yield* pollActiveLink('Timber Joints');
            }),
        ),
    );

    it.effect('supports carousel toolbar overview and advancing slides', () =>
        Effect.scoped(
            Effect.gen(function* () {
                yield* setDesktopViewport();
                yield* mountCase(SiteCases.carouselControls);
                const overview = page.getByRole('button', { name: 'Overview' });
                yield* clickLocator(overview);
                yield* pressKey('{Escape}');
                const next = page.getByRole('button', { name: 'Next composition' });
                yield* expectVisible(next);
                yield* clickLocator(next);
                yield* pollDisabled(next);
            }),
        ),
    );
});
