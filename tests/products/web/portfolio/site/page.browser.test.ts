import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/portfolio/site/page.css';
import { expect, it } from '@effect/vitest';
import { SitePageCases } from '@rasm/portfolio/site/page.cases';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page, userEvent } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const INDEX_ON_GLASS = { rule: 'color-contrast', outcome: 'incomplete', target: 'label > .eyebrow', reasons: ["Element's background color could not be determined due to a background gradient"] } as const;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { site: SitePageCases.visitor, undecided: [INDEX_ON_GLASS] },
    { site: SitePageCases.signedIn, undecided: [INDEX_ON_GLASS] },
    { site: SitePageCases.empty, undecided: [] },
    { site: SitePageCases.storedBlanks, undecided: [INDEX_ON_GLASS] },
])(
    'passes axe-core WCAG 2.2 AA for $site.name, but for the index on glass axe cannot decide',
    Effect.fnUntraced(function* ({ site, undecided }) {
        const container = yield* attachElement('div');
        yield* BrowserCase.mount(site, container);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual(undecided);
    }),
);

it.effect(
    'closes the contact sheet on Escape and returns focus to its Contact sheet button',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(1280, 900));
        yield* BrowserCase.mount(SitePageCases.carouselControls, yield* attachElement('div'));
        yield* Effect.promise(async () => {
            const sheet = page.getByRole('dialog', { name: 'Contact sheet' });
            const opener = page.getByRole('button', { name: 'Contact sheet' });
            await userEvent.click(opener);

            await expect.element(sheet).toBeVisible();

            await userEvent.keyboard('{Escape}');

            await expect.element(sheet).not.toBeInTheDocument();
            await expect.element(opener).toHaveFocus();
            await expect.element(opener).toHaveAttribute('aria-expanded', 'false');
        });
    }),
);

it.effect(
    'shows the composition chosen in the contact sheet by arrow and Enter',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(1280, 900));
        yield* BrowserCase.mount(SitePageCases.carouselControls, yield* attachElement('div'));
        yield* Effect.promise(async () => {
            await userEvent.click(page.getByRole('button', { name: 'Contact sheet' }));

            await expect.element(page.getByRole('option', { name: 'Composition 1' })).toHaveFocus();

            await userEvent.keyboard('{ArrowRight}');

            await expect.element(page.getByRole('option', { name: 'Composition 2' })).toHaveFocus();

            await userEvent.keyboard('{Enter}');

            await expect.element(page.getByRole('dialog', { name: 'Contact sheet' })).not.toBeInTheDocument();
            await expect.element(page.getByRole('status').filter({ hasText: '2 of 2' })).toBeInTheDocument();
        });
    }),
);
