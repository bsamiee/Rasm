import { expect, type Page } from '@playwright/test';
import { Function } from 'effect';
import { ToastPage } from '#/toast-page';

// --- [FIXTURES] ------------------------------------------------------------------------

const ARTICLE_URL = 'https://page.test/articles/ledger?sort=desc#totals';

const it = ToastPage.test.extend<{ readonly shareable: ToastPage }>({
    shareable: async ({ toast }, use) => {
        await toast.open();
        await toast.acceptShares();
        await toast.show();
        await use(toast);
    },
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SHARE_BUTTON]

(
    [
        {
            tab: 'an http: tab whose navigator.canShare accepts every share',
            url: 'http://page.test/plain',
            buttons: 1,
            install: () => {
                Object.assign(navigator, { share: () => Promise.resolve(), canShare: () => true });
            },
        },
        {
            tab: 'an https: tab whose navigator.canShare accepts only the URL and title of the tab',
            url: ARTICLE_URL,
            buttons: 1,
            install: () => {
                Object.assign(navigator, { share: () => Promise.resolve(), canShare: ({ url, title }: ShareData) => url === location.href && title === document.title });
            },
        },
        {
            tab: 'a file: tab whose navigator.canShare accepts every share',
            url: 'file:///ledger.html',
            buttons: 0,
            install: () => {
                Object.assign(navigator, { share: () => Promise.resolve(), canShare: () => true });
            },
        },
        {
            tab: 'a tab where navigator.canShare refuses the link',
            url: ARTICLE_URL,
            buttons: 0,
            install: () => {
                Object.assign(navigator, { share: () => Promise.resolve(), canShare: () => false });
            },
        },
        {
            tab: 'a tab of a browser without Web Share',
            url: ARTICLE_URL,
            buttons: 0,
            install: () => {
                ['share', 'canShare'].forEach((name) => {
                    Reflect.deleteProperty(Navigator.prototype, name);
                });
            },
        },
    ] as const
).forEach(({ tab, url, buttons, install }) =>
    it(`draws ${buttons} share buttons on ${tab}`, async ({ extension, toast }) => {
        await extension.allowFileAccess(new URL(url).protocol === 'file:');
        await toast.open({ url });
        await toast.installWebShare(install);

        await toast.show();

        await expect(toast.share).toHaveCount(buttons);
    }),
);

// --- [SHARING]

(
    [
        { titled: 'titled Ledger', data: { url: ARTICLE_URL, title: 'Ledger' } },
        { titled: 'with no title', data: { url: ARTICLE_URL } },
    ] as const
).forEach(({ titled, data }) =>
    it(`shares ${Object.keys(data).join(' and ')} once on a click on the share button of a page ${titled}`, async ({ toast }) => {
        await toast.open({ title: '', ...data });
        await toast.acceptShares();
        await toast.show();

        await toast.share.click();

        await expect.poll(() => toast.evaluate(() => globalThis.shares.map((share) => share.data))).toStrictEqual([data]);
    }),
);

it('stays open with its timeout paused while a share it started is pending, then closes once the share resolves', async ({ page, shareable }) => {
    await shareable.share.click();
    await page.mouse.move(0, 400);
    await page.getByRole('textbox', { name: 'Other' }).focus();

    await expect.poll(() => shareable.timeout(([animation]) => animation?.playState)).toBe('paused');
    await shareable.settleShare(() => globalThis.shares.at(-1)?.resolve());
    await expect(shareable.popover).toBeHidden();
});

// --- [TIMEOUT]

(
    [
        { rest: 'the pointer', enter: (_page: Page, { share }: ToastPage) => share.hover(), leave: (page: Page) => page.mouse.move(0, 400) },
        { rest: 'keyboard focus', enter: (page: Page) => page.keyboard.press('Tab'), leave: (page: Page) => page.keyboard.press('Shift+Tab') },
    ] as const
).forEach(({ rest, enter, leave }) =>
    it(`pauses its timeout while ${rest} rests on the share button and runs it again after`, async ({ page, toast }) => {
        await toast.open();
        await toast.acceptShares();
        await page.getByRole('textbox', { name: 'Draft' }).focus();
        await toast.show();
        const readPlayState = () => toast.timeout(([animation]) => animation?.playState);
        await expect.poll(readPlayState).toBe('running');

        await enter(page, toast);
        await expect.poll(readPlayState).toBe('paused');
        await leave(page);

        await expect.poll(readPlayState).toBe('running');
    }),
);

it('runs its timeout on under the hover a tap leaves on a screen with no hovering pointer', async ({ page, context, toast }) => {
    await toast.open();
    await toast.acceptShares();
    const session = await context.newCDPSession(page);
    await session.send('Emulation.setTouchEmulationEnabled', { enabled: true });
    await toast.show();

    await toast.share.hover();

    expect(await toast.popover.evaluate((element) => [matchMedia('(hover: none)').matches, element.matches(':hover')])).toStrictEqual([true, true]);
    expect(await toast.timeout(([animation]) => animation?.playState)).toBe('running');
});

it('keeps one toast and restarts its timeout when a second action finds it partway through', async ({ page, extension, toast }) => {
    await toast.open();
    await toast.show();
    await toast.timeout(([animation]) => {
        animation?.pause();
        Object.assign(animation ?? {}, { currentTime: 1000 });
    });

    await extension.triggerAction(page);

    await expect.poll(() => toast.timeout((animations) => animations.map(({ currentTime }) => currentTime))).toStrictEqual([0]);
    await expect(toast.host).toHaveCount(1);
});

// --- [KEYBOARD]

it('leaves the toast open and Escape to the page while focus rests outside the toast', async ({ page, toast }) => {
    await toast.open({ body: '<input aria-label="Draft" onkeydown="document.body.dataset.key = event.key">' });
    await toast.acceptShares();
    await toast.show();

    await page.getByRole('textbox', { name: 'Draft' }).press('Escape');

    await expect(page.locator('body')).toHaveAttribute('data-key', 'Escape');
    expect(await toast.popover.evaluate((element) => element.matches(':popover-open'))).toBe(true);
});

(
    [
        { dismissal: 'Escape', dismiss: (page: Page) => page.keyboard.press('Escape') },
        { dismissal: 'Enter and a resolved share', dismiss: (page: Page, toast: ToastPage) => page.keyboard.press('Enter').then(() => toast.settleShare(() => globalThis.shares.at(-1)?.resolve())) },
        { dismissal: 'Enter and a canceled share', dismiss: (page: Page, toast: ToastPage) => page.keyboard.press('Enter').then(() => toast.settleShare(() => globalThis.shares.at(-1)?.reject(new DOMException('Share canceled', 'AbortError')))) },
    ] as const
).forEach(({ dismissal, dismiss }) =>
    it(`closes and returns focus to the field focused before the share button on ${dismissal}`, async ({ page, shareable }) => {
        await page.getByRole('textbox', { name: 'Draft' }).focus();
        await page.keyboard.press('Tab');
        await expect(shareable.share).toBeFocused();

        await dismiss(page, shareable);

        await expect(shareable.popover).toBeHidden();
        await expect(page.getByRole('textbox', { name: 'Draft' })).toBeFocused();
    }),
);

it('leaves focus on the page itself when focus reached the share button from outside the page and Escape closes the toast', async ({ page, shareable }) => {
    await shareable.share.focus();

    await page.keyboard.press('Escape');

    await expect(shareable.popover).toBeHidden();
    expect(await page.evaluate(() => document.activeElement === document.body)).toBe(true);
});

it('leaves focus where it is when its timeout ends after focus moved from the share button to another field', async ({ page, shareable }) => {
    await page.getByRole('textbox', { name: 'Draft' }).focus();
    await page.keyboard.press('Tab');
    await expect(shareable.share).toBeFocused();
    await page.getByRole('textbox', { name: 'Other' }).click();

    await shareable.timeout(([animation]) => animation?.finish());

    await expect(shareable.popover).toBeHidden();
    await expect(page.getByRole('textbox', { name: 'Other' })).toBeFocused();
});

// --- [ACCESSIBILITY]

it('keeps keyboard focus on the share button through a second action', async ({ page, extension, shareable }) => {
    await page.getByRole('textbox', { name: 'Draft' }).focus();
    await page.keyboard.press('Tab');
    await expect(shareable.share).toBeFocused();
    await shareable.timeout(([animation]) => Object.assign(animation ?? {}, { currentTime: 1000 }));

    await extension.triggerAction(page);

    await expect.poll(() => shareable.timeout(([animation]) => animation?.currentTime)).toBe(0);
    await expect(shareable.share).toBeFocused();
});

it('announces its text to screen readers on each action', async ({ page, extension, toast }) => {
    await toast.open({ body: '<ul></ul>' });
    await toast.show();
    const text = await extension.startWorker().then((worker) => worker.evaluate(() => browser.i18n.getMessage('copied')));
    await toast.evaluate(() => {
        [Document.prototype, Element.prototype].forEach((prototype) => {
            Object.assign(prototype, { ariaNotify: (announcement: string) => document.querySelector('ul')?.append(Object.assign(document.createElement('li'), { textContent: announcement })) });
        });
    });

    await extension.triggerAction(page);
    await expect(page.getByRole('listitem')).toHaveText([text]);
    await extension.triggerAction(page);

    await expect(page.getByRole('listitem')).toHaveText([text, text]);
});

// --- [PAGE]

it('shows on a page that painted and still parses behind a script that has not loaded', async ({ page, context, toast }) => {
    await context.route('https://page.test/held.js', Function.constVoid);
    await context.route('https://page.test/loading', (route) => route.fulfill({ contentType: 'text/html', body: `<!doctype html><title>Loading</title><p>${'Painted '.repeat(30)}</p><script src="/held.js"></script>` }));
    await page.goto('https://page.test/loading', { waitUntil: 'commit' });
    await page.waitForFunction(() => performance.getEntriesByName('first-contentful-paint').length === 1);

    await toast.show();

    expect(await page.evaluate(() => document.readyState)).toBe('loading');
});
