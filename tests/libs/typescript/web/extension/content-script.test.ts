import { expect } from 'vitest';
import manifest from '#/sample-extension/manifest.json' with { type: 'json' };
import { it } from '#/unpacked-extension';

// --- [TESTS] ---------------------------------------------------------------------------

it('runs the script, the style sheet and the rules an extension declares for a page', async ({ page, website }) => {
    await website.locator(`html[data-extension="${manifest.name}"]`).waitFor({ state: 'attached' });

    await expect(website.evaluate(() => getComputedStyle(document.documentElement).tabSize)).resolves.toBe('3');
    await expect(page.evaluate(() => browser.declarativeNetRequest.getEnabledRulesets())).resolves.toStrictEqual(['drawings']);
});
