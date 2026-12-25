import { expect } from '@playwright/test';
import { SwitcherPage } from '#/switcher-page';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = SwitcherPage.test;

// --- [TESTS] ---------------------------------------------------------------------------

it('switches to the selected tab when the modifier is released inside a cross-origin subframe', async ({ page, context, switcher }) => {
    await switcher.openTab('https://peer.test/', 'Peer');
    await context.route('https://frame.test/', (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Frame</title><input aria-label="Inner">' }));
    await switcher.open({ body: '<iframe title="Cross-origin subframe" src="https://frame.test/"></iframe>' });
    const inner = page.frameLocator('iframe').getByRole('textbox', { name: 'Inner' });
    await inner.click();
    await switcher.pressShortcut();

    await inner.dispatchEvent('keyup', { key: 'Shift', altKey: true });
    await expect(switcher.host).toHaveCount(1);
    await inner.dispatchEvent('keyup', { key: 'Alt' });

    await expect(switcher.host).toHaveCount(0);
    await expect.poll(() => switcher.activeUrl()).toBe('https://peer.test/');
});
