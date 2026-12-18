import { expect } from '@playwright/test';
import { Messages } from '@rasm/testing/playwright/extension/messages';
import { PageActions } from '@rasm/testing/playwright/extension/page-actions';
import { it } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('opens cold after service-worker stop and opens warm after cancel', async ({ page, origins, extension, openSite, openOverlay, dismissOverlay }) => {
    await openSite('https://alpha.example/one', 'Alpha One');
    await page.goto(origins.url('/'));
    await page.bringToFront();
    await page.getByRole('textbox', { name: 'Input' }).focus();
    await extension.stop();

    const cold = await openOverlay(page);
    await expect(cold.locator('.card[aria-selected="true"] .card-title')).toHaveText('Alpha One');
    await dismissOverlay(page);
    await expect(page.getByRole('textbox', { name: 'Input' })).toBeFocused();

    const warm = await openOverlay(page);
    await expect(warm.locator('.card[aria-selected="true"] .card-title')).toHaveText('Alpha One');
});

it('keeps the active overlay when a port without a session sends cancel', async ({ page, origins, openSite, openOverlay, dismissOverlay }) => {
    await openSite('https://atlas.example/', 'Atlas Map');
    await page.goto(origins.url('/'));
    await page.bringToFront();
    const panel = await openOverlay(page, 'action');

    await panel.evaluate(() => {
        const { promise, resolve } = Promise.withResolvers<void>();
        const port = browser.runtime.connect({ name: 'varaq-switcher' });
        port.onDisconnect.addListener(() => resolve());
        port.postMessage({ _tag: 'Cancel' });
        port.postMessage({ _tag: 'Ready', key: 'unattached', mode: 'overlay' });
        return promise;
    });

    await expect(panel.locator('.card[aria-selected="true"] .card-title')).toHaveText('Atlas Map');
    await dismissOverlay(page);
});

it('opens latched when the toolbar action wakes a stopped service worker and again while it runs', async ({ page, origins, extension, openSite, actionPopup, waitOverlay, openOverlay, dismissOverlay }) => {
    await openSite('https://wake.example/', 'Wake Peer');
    await page.goto(origins.url('/'));
    await page.bringToFront();
    await expect.poll(actionPopup).toBe('');
    await extension.stop();

    await PageActions.act(extension, page);
    const woken = await waitOverlay(page);
    await expect(woken.locator('.monolith')).toHaveAttribute('data-latched', 'true');
    await expect(woken.locator('.card[aria-selected="true"] .card-title')).toHaveText('Wake Peer');
    await dismissOverlay(page);

    const running = await openOverlay(page, 'action');
    await expect(running.locator('.monolith')).toHaveAttribute('data-latched', 'true');
    await expect(running.locator('.card[aria-selected="true"] .card-title')).toHaveText('Wake Peer');
    await dismissOverlay(page);
});

it('steps once per press through tabs in visit order when tab switches and presses arrive back-to-back', async ({ page, origins, extension, openSite, waitOverlay, dismissOverlay }) => {
    await openSite('https://one.example/', 'Tab One');
    await openSite('https://two.example/', 'Tab Two');
    await openSite('https://three.example/', 'Tab Three');
    await page.goto(origins.url('/'));

    const worker = await extension.liveWorker();
    await worker.evaluate(
        async (visited) => {
            const open = await browser.tabs.query({});
            const switched = await Promise.all(visited.map((url) => browser.tabs.update(open.find((tab) => tab.url === url)?.id ?? browser.tabs.TAB_ID_NONE, { active: true })));
            const dispatch: unknown = Reflect.get(browser.commands.onCommand, 'dispatch');
            return typeof dispatch === 'function'
                ? Promise.all([Reflect.apply(dispatch, browser.commands.onCommand, ['cycle-forward', switched.at(-1)]), Reflect.apply(dispatch, browser.commands.onCommand, ['cycle-forward', switched.at(-1)])])
                : Promise.reject(new TypeError('browser.commands.onCommand.dispatch is unavailable'));
        },
        ['https://one.example/', 'https://two.example/', origins.url('/')],
    );

    const panel = await waitOverlay(page);
    await expect(panel.locator('.card-title').filter({ hasNotText: 'about:blank' })).toHaveText(['Origin', 'Tab Two', 'Tab One', 'Tab Three']);
    await expect(panel.locator('.card[aria-selected="true"] .card-title')).toHaveText('Tab One');

    await PageActions.command(extension, 'cycle-forward', page);
    await expect(panel.locator('.card[aria-selected="true"] .card-title')).toHaveText('Tab Three');
    await dismissOverlay(page);
});

it('switches straight to the previous tab without revealing the panel when the modifier is released before it draws', async ({ page, origins, extension, openSite, activeTabUrl }) => {
    await openSite('https://previous.example/', 'Previous Tab');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    await Messages.watch(extension);
    await Messages.clear(extension);
    await page.evaluate(() => {
        const mounted = new MutationObserver(() => {
            if (document.querySelector('varaq-switcher') !== null) {
                mounted.disconnect();
                globalThis.dispatchEvent(new KeyboardEvent('keyup', { key: 'Alt', bubbles: true }));
            }
        });
        mounted.observe(document.documentElement, { childList: true });
    });
    await PageActions.command(extension, 'cycle-forward', page);

    await expect.poll(activeTabUrl).toBe('https://previous.example/');
    const told = await Messages.list(extension);
    expect(told.flatMap(({ kind, channel, payload }) => (kind === 'port-out' && channel === 'varaq-host' ? [payload] : []))).toStrictEqual([expect.objectContaining({ _tag: 'Open', reveal: false }), expect.objectContaining({ _tag: 'Close' })]);
});

it('transitions Hold to Latched on typing, stays Latched with focus on delete-all, cancels on 1 Escape, and unlatches on Alt+Tab', async ({ page, origins, openSite, openOverlay, dismissOverlay, waitClosed, activeTabUrl }) => {
    await openSite('https://atlas.example/', 'Atlas Map');
    await openSite('https://beacon.example/', 'Beacon Log');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page);
    await expect(panel.locator('.monolith')).toHaveAttribute('data-latched', 'false');
    await page.keyboard.type('at');
    await expect(panel.locator('.monolith')).toHaveAttribute('data-latched', 'true');
    await expect(panel.locator('.query-input')).toBeFocused();
    await expect(panel.locator('.query-input')).toHaveValue('at');

    await page.keyboard.press('Backspace');
    await page.keyboard.press('Backspace');
    await expect(panel.locator('.query-input')).toHaveValue('');
    await expect(panel.locator('.monolith')).toHaveAttribute('data-latched', 'true');
    await expect(panel.locator('.query-input')).toBeFocused();

    await dismissOverlay(page);
    expect(await activeTabUrl()).toBe(origins.url('/'));

    const latched = await openOverlay(page, 'action');
    await expect(latched.locator('.monolith')).toHaveAttribute('data-latched', 'true');
    await page.keyboard.down('Alt');
    await page.keyboard.down('Tab');
    await page.keyboard.up('Tab');
    await expect(latched.locator('.monolith')).toHaveAttribute('data-latched', 'false');
    await page.keyboard.up('Alt');
    await waitClosed(page);
    await expect.poll(activeTabUrl).toBe('https://atlas.example/');
});

it('relays keyup release from a cross-origin subframe to commit the selected tab', async ({ page, origins, openSite, openOverlay, waitClosed, activeTabUrl }) => {
    await openSite('https://peer.example/', 'Peer Destination');
    await page.goto(origins.url('/cross-origin-frame'));
    await page.bringToFront();
    const input = page.frameLocator('#cross-origin').getByRole('textbox', { name: 'Inner' });
    await input.click();

    await openOverlay(page);
    await input.dispatchEvent('keyup', { key: 'Alt' });

    await waitClosed(page);
    await expect.poll(activeTabUrl).toBe('https://peer.example/');
});

it('handles Backspace and Ctrl+W heir-on-remove, Ctrl+M/P/D/S tab actions, Cmd/Ctrl+1..9 jump, and Cmd/Ctrl+K Action Sheet', async ({ page, origins, extension, openSite, openOverlay, waitClosed, activeTabUrl }) => {
    const t1 = await openSite('https://first.example/', 'First Tab');
    await openSite('https://second.example/', 'Second Tab');
    const t3 = await openSite('https://third.example/', 'Third Tab');
    const t4 = await openSite('https://fourth.example/', 'Fourth Tab');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page);
    await expect(panel.locator('.card[aria-selected="true"] .card-title')).toHaveText('Fourth Tab');
    await page.keyboard.down('Alt');
    await panel.locator('.query-input').dispatchEvent('keydown', { key: 'Backspace', altKey: true });
    await expect(panel.locator('.card[aria-selected="true"] .card-title')).toHaveText('Third Tab');
    expect(t4.isClosed()).toBe(true);

    await page.keyboard.press('Control+w');
    await expect(panel.locator('.card[aria-selected="true"] .card-title')).toHaveText('Second Tab');
    expect(t3.isClosed()).toBe(true);

    await page.keyboard.press('Control+m');
    await expect(panel.locator('.card[aria-selected="true"] .badge-audio')).toBeVisible();
    await page.keyboard.press('Control+p');
    await expect(panel.locator('.card[aria-selected="true"] .inline-pin')).toBeVisible();
    await page.keyboard.press('Control+d');
    await expect(panel.locator('.telemetry-tag', { hasText: '×2' })).toBeVisible();
    await page.keyboard.press('Control+s');
    await expect(panel.locator('.card[aria-selected="true"]')).toHaveAttribute('data-asleep', 'true');

    await page.keyboard.press('ControlOrMeta+k');
    await expect(panel.locator('.action-sheet')).toBeVisible();
    await page.keyboard.up('Alt');
    await expect(panel.locator('.action-input')).toBeFocused();
    await page.keyboard.type('unpin');
    await page.keyboard.press('Enter');
    await expect(panel.locator('.action-sheet')).toBeHidden();
    await expect(panel.locator('.query-input')).toBeFocused();
    await expect(panel.locator('.card[aria-selected="true"] .inline-pin')).toHaveCount(0);

    await panel.locator('.query-input').dispatchEvent('keydown', { key: '1', ctrlKey: true });
    await waitClosed(page);
    expect(await activeTabUrl()).toBe(origins.url('/'));

    const worker = await extension.liveWorker();
    expect(t1.isClosed()).toBe(false);
    expect(await worker.evaluate(() => browser.tabs.query({ url: 'https://second.example/*' }).then((tabs) => tabs.some((tab) => tab.discarded)))).toBe(true);
    const total = await worker.evaluate(() => browser.tabs.query({}).then((tabs) => tabs.length));
    expect(total).toBeGreaterThanOrEqual(4);
});

it('keeps the selection on a tab Chrome replaces while the switcher is open', async ({ page, origins, extension, openSite, openOverlay }) => {
    await openSite('https://kept.example/', 'Kept Tab');
    await openSite('https://swapped.example/', 'Swapped Tab');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page, 'action');
    const selected = panel.locator('.card[aria-selected="true"]');
    await expect(selected.locator('.card-title')).toHaveText('Swapped Tab');
    const worker = await extension.liveWorker();
    const removed = await worker.evaluate(() => browser.tabs.query({ url: 'https://swapped.example/*' }).then(([tab]) => (tab?.id === undefined ? Promise.reject(new TypeError('swapped tab is missing')) : browser.tabs.discard(tab.id).then(() => tab.id))));

    await expect(selected).toHaveAttribute('data-asleep', 'true');
    await expect(selected.locator('.card-title')).toHaveText('Swapped Tab');
    await expect(selected).not.toHaveAttribute('id', `card-tab:${removed}`);
});

it('toggles Split View with Alt+Enter and restores recently closed tabs via /c', async ({ page, origins, extension, openSite, openOverlay, waitClosed, activeTabUrl }) => {
    const closedTab = await openSite('https://closed-doc.example/notes', 'Closed Notes');
    await closedTab.close();
    await openSite('https://split-peer.example/', 'Split Peer');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    const worker = await extension.liveWorker();
    const panel = await openOverlay(page, 'action');
    await expect(panel.locator('.card[aria-selected="true"] .card-title')).toHaveText('Split Peer');
    await page.keyboard.press('Alt+Enter');
    await expect.poll(() => worker.evaluate(() => browser.tabs.query({ url: 'https://split-peer.example/*' }).then(([tab]) => tab?.splitViewId ?? browser.tabs.SPLIT_VIEW_ID_NONE))).not.toBe(-1);
    await expect(panel.locator('.split-bridge')).toHaveCount(1);

    await page.keyboard.press('Alt+Enter');
    await expect.poll(() => worker.evaluate(() => browser.tabs.query({ url: 'https://split-peer.example/*' }).then(([tab]) => tab?.splitViewId ?? browser.tabs.SPLIT_VIEW_ID_NONE))).toBe(-1);

    await page.keyboard.type('/c');
    await expect(panel.locator('.card[aria-selected="true"] .card-title')).toHaveText('Closed Notes');
    await panel.locator('.query-input').dispatchEvent('keydown', { key: 'Enter' });
    await waitClosed(page);
    await expect.poll(activeTabUrl).toBe('https://closed-doc.example/notes');
});
