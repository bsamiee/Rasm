import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [TESTS] ---------------------------------------------------------------------------

it('writes messages into text, attributes, and nested templates in the language of the browser', async ({ page }) => {
    const localized = await page.evaluate(() => {
        const main = document.createElement('main');
        main.innerHTML = '<h1 data-message="title">Untranslated</h1><input data-message-placeholder="query" value="hatch"><template><button data-message="title" data-message-aria-label="query"></button><template><span data-message="title"></span></template></template><span data-messages="title">Filename</span>';
        globalThis.window.modules.localize(main);
        return main.outerHTML;
    });

    expect(localized).toBe(
        '<main lang="en-US" dir="ltr"><h1 data-message="title">Choose a drawing</h1><input data-message-placeholder="query" value="hatch" placeholder="Filter drawings"><template><button data-message="title" data-message-aria-label="query" aria-label="Filter drawings">Choose a drawing</button><template><span data-message="title">Choose a drawing</span></template></template><span data-messages="title">Filename</span></main>',
    );
});
