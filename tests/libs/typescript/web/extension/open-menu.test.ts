import type { Page } from '@playwright/test';
import { Array } from 'effect';
import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [OPERATIONS] ----------------------------------------------------------------------

const existingRows = (page: Page, ids: readonly string[]) =>
    page.evaluate((rowIds) => {
        const { Effect } = globalThis.window.modules;
        return Effect.runPromise(Effect.filter(rowIds, (id) => Effect.isSuccess(Effect.tryPromise({ try: () => browser.contextMenus.update(id, { title: id }), catch: String }))));
    }, ids);

// --- [TESTS] ---------------------------------------------------------------------------

it('runs the pick of a nested row inside its click, while Chrome still grants the gesture behind it', async ({ page }) => {
    const picked = await page.evaluate(async () => {
        const { Effect, openMenu } = globalThis.window.modules;
        const heard = new Set<unknown>();
        return Effect.runPromise(
            Effect.scoped(
                Effect.gen(function* () {
                    yield* openMenu([
                        { id: 'units', title: 'Units', children: [{ id: 'mm', title: 'Millimeters', type: 'radio', pick: ({ checked }, tab) => Effect.sync(() => heard.add([checked, tab?.title])) }] },
                        { id: 'help', title: 'Help', pick: () => Effect.sync(() => heard.add('help')) },
                    ]);
                    const { onClicked } = browser.contextMenus;
                    const dispatch: unknown = Reflect.get(onClicked, 'dispatch');
                    (typeof dispatch === 'function' ? dispatch : undefined)?.apply(onClicked, [{ menuItemId: 'mm', checked: true }, { title: 'Floor plan' }]);
                    return [...heard];
                }),
            ),
        );
    });

    expect(picked).toStrictEqual([[true, 'Floor plan']]);
});

it('replaces the rows an earlier run left, and later its own', async ({ page }) => {
    await page.evaluate(() => {
        const { Effect, openMenu } = globalThis.window.modules;
        return Effect.runPromise(
            Effect.scoped(
                openMenu([
                    { id: 'earlier', title: 'Earlier' },
                    { id: 'both', title: 'Both' },
                ]),
            ),
        );
    });
    await page.evaluate(() => {
        const { Effect, openMenu } = globalThis.window.modules;
        return Effect.runPromise(Effect.scoped(Effect.flatMap(openMenu([{ id: 'both', title: 'Both' }]), ({ update }) => Effect.all([update([{ id: 'middle', title: 'Middle' }]), update([{ id: 'last', title: 'Last' }])], { concurrency: 'unbounded', discard: true }))));
    });

    await expect(existingRows(page, ['earlier', 'both', 'middle', 'last'])).resolves.toStrictEqual(['last']);
});

it.for([
    { count: 6, moved: [] },
    { count: 7, moved: ['row-6', 'row-7'] },
])('keeps every one of $count rows in reach of an icon showing six, moving $moved under one more', async ({ count, moved }, { page }) => {
    const ids = Array.makeBy(count, (index) => `row-${index + 1}`);
    await page.evaluate(async (rows) => {
        const { Effect, openMenu } = globalThis.window.modules;
        await Effect.runPromise(Effect.scoped(openMenu(rows.map((id) => ({ id, title: id })))));
        await Effect.runPromise(Effect.ignore(Effect.tryPromise({ try: () => browser.contextMenus.remove('overflow'), catch: String })));
    }, ids);

    await expect(existingRows(page, ids)).resolves.toStrictEqual(ids.filter((id) => !moved.some((other) => other === id)));
});

it('fails naming the row Chrome refuses', async ({ page }) => {
    const refused = await page.evaluate(() => {
        const { Effect, openMenu } = globalThis.window.modules;
        return Effect.runPromise(
            Effect.scoped(
                Effect.flip(
                    openMenu([
                        { id: 'same', title: 'One' },
                        { id: 'same', title: 'Two' },
                    ]),
                ),
            ),
        ).then(({ subject, reason }) => ({ subject, reason }));
    });

    expect(refused).toStrictEqual({ subject: 'menu item same', reason: { _tag: 'Refused', detail: 'Cannot create item with duplicate id same' } });
});
