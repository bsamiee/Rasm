import { AxeBuilder } from '@axe-core/playwright';
import { expect, type Page } from '@playwright/test';
import { PageActions } from '@rasm/testing/playwright/extension/page-actions';
import { PageMetrics } from '@rasm/testing/playwright/page-metrics';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { it } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFUSED = { 'permissions-policy': 'web-share=()' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const assertZeroAxe = async (page: Page) => {
    const { violations } = await new AxeBuilder({ page })
        .setLegacyMode(true)
        .withTags([...Accessibility.tags])
        .analyze();
    expect(violations.map(({ id, nodes }) => ({ id, targets: nodes.map(({ target }) => target) }))).toStrictEqual([]);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('has zero axe violations on visible toast in both offered and plain states', async ({ page, open, armed, extension, toast, button, settled }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await open('/a11y-offered', '<main><h1>Article</h1><p>Body copy</p></main>');
    await armed('offered');
    await PageActions.act(extension, page);
    await expect(toast).toBeVisible();
    await expect(button).toBeVisible();
    await settled();
    await assertZeroAxe(page);

    await open('/a11y-plain', '<main><h1>Article</h1><p>Body copy</p></main>', REFUSED);
    await PageActions.act(extension, page);
    await expect(toast).toBeVisible();
    await expect(button).toHaveCount(0);
    await settled();
    await assertZeroAxe(page);
});

it('keeps the host page layout stable when showing and hiding the toast', async ({ page, open, extension, toast, hold }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await open('/cls', '<main><h1>Layout stability</h1><p>Stable body</p></main>', REFUSED);

    await PageMetrics.assertStableLayout(page, async () => {
        await PageActions.act(extension, page);
        await expect(toast).toBeVisible();
        await hold.seek(1);
        await expect(page.locator('mezrab-toast')).toHaveCount(0);
    });
});
