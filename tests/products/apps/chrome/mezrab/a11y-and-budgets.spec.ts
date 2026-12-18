import { AxeBuilder } from '@axe-core/playwright';
import { expect, mergeTests, type Page } from '@playwright/test';
import { Budgets } from '@rasm/testing/playwright/budgets';
import { FixtureServer } from '@rasm/testing/playwright/fixture-server';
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

const test = mergeTests(it, FixtureServer.test);

test('has zero axe violations on visible toast in both offered and plain states', async ({ page, open, armed, extension, toast, button, settled }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await open('/a11y-offered', '<main><h1>Article</h1><p>Body copy</p></main>');
    await armed('offered');
    await extension.act(page);
    await expect(toast).toBeVisible();
    await expect(button).toBeVisible();
    await settled();
    await assertZeroAxe(page);

    await open('/a11y-plain', '<main><h1>Article</h1><p>Body copy</p></main>', REFUSED);
    await extension.act(page);
    await expect(toast).toBeVisible();
    await expect(button).toHaveCount(0);
    await settled();
    await assertZeroAxe(page);
});

test('keeps the host page layout stable when showing and hiding the toast', async ({ page, open, extension, toast, hold }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await open('/cls', '<main><h1>Layout stability</h1><p>Stable body</p></main>', REFUSED);

    await Budgets.assertStableLayout(page, async () => {
        await extension.act(page);
        await expect(toast).toBeVisible();
        await hold.seek(1);
        await expect(page.locator('mezrab-toast')).toHaveCount(0);
    });
});

test('handles an image/svg+xml document without crashing or mounting a toast', async ({ page, fixtures, extension }) => {
    await page.goto(fixtures.url('/svg'));
    await page.bringToFront();

    await extension.act(page);

    await expect.poll(() => extension.toolbar(page)).toMatchObject({ badge: '✓' });
    await expect(page.locator('mezrab-toast')).toHaveCount(0);
});
