import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/portfolio/site/theme.css';
import { expect, it } from '@effect/vitest';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { page, userEvent } from 'vitest/browser';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([SiteCases.visitor, SiteCases.signedIn, SiteCases.empty, SiteCases.storedBlanks])(
    'passes axe-core WCAG 2.2 AA for $name',
    Effect.fnUntraced(function* (site) {
        const container = yield* attachElement('div');
        yield* BrowserCase.mount(site, container);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.effect(
    'closes the contact sheet on Escape and returns focus to its Overview button',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(1280, 900));
        yield* BrowserCase.mount(SiteCases.carouselControls, yield* attachElement('div'));
        yield* Effect.promise(async () => {
            const sheet = page.getByRole('dialog', { name: 'Contact sheet' });
            const opener = page.getByRole('button', { name: 'Overview' });
            await userEvent.click(opener);

            await expect.element(sheet).toBeVisible();

            await userEvent.keyboard('{Escape}');

            await expect.element(sheet).not.toBeInTheDocument();
            await expect.element(opener).toHaveFocus();
            await expect.element(opener).toHaveAttribute('aria-expanded', 'false');
        });
    }),
);
