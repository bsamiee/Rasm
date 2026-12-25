import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect, Stream } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { NavigationListCases } from '#/navigation/list.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const findLink = (name: string) => page.getByRole('link', { name, exact: true });

const hasCurrent = (name: string, mark: string) => Effect.promise(() => expect.element(findLink(name)).toHaveAttribute('aria-current', mark));

const press = (role: 'button' | 'link', name: string) => Effect.promise(() => userEvent.click(page.getByRole(role, { name, exact: true })));

const waitForScrollEnd = <A>(scroll: () => A | Promise<A>) => Effect.all([Stream.runHead(Stream.fromEventListener(document, 'scrollend')), Effect.promise(async () => scroll())], { concurrency: 'unbounded', discard: true });

const scrollPageTo = (top: number) => waitForScrollEnd(() => globalThis.scrollTo({ top, behavior: 'instant' }));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'marks the section a scroll reaches, and reports none back above the first',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(NavigationListCases.report);
        yield* scrollPageTo(950);
        yield* hasCurrent('Site', 'location');
        yield* scrollPageTo(1850);
        yield* hasCurrent('Plan', 'location');
        yield* scrollPageTo(0);
        yield* expectStatus('Reports', /plan introduction$/v);
        yield* Effect.promise(() => expect.element(findLink('Plan')).not.toHaveAttribute('aria-current'));
    }),
);

it.live(
    'marks the short section a link asked for where the page cannot scroll it to the top',
    Effect.fnUntraced(function* () {
        yield* openCase(NavigationListCases.report);
        yield* waitForScrollEnd(() => userEvent.click(findLink('Credits')));
        yield* hasCurrent('Credits', 'location');
        yield* press('link', 'Contact');
        yield* hasCurrent('Contact', 'location');
    }),
);

it.live(
    'marks the nearest page above the one shown and opens its group, and scroll both with the address',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(NavigationListCases.column);
        yield* hasCurrent('Houses', 'true');
        yield* Effect.promise(() => expect.element(findLink('Houses')).toBeVisible());
        assert.strictEqual(container.querySelectorAll('[aria-current]').length, 1);
        yield* press('button', 'Follow');
        yield* hasCurrent('Terrain', 'true');
        assert.strictEqual(container.querySelectorAll('[aria-current]').length, 1);
    }),
);

it.live(
    'names the reason a link is off, and leads nowhere by it',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(NavigationListCases.column);
        yield* Effect.promise(() => expect.element(findLink('Prices')).toHaveAccessibleDescription('Opens in spring'));
        assert.isFalse(findLink('Prices').element().hasAttribute('href'));
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.live.each([
    { state: NavigationListCases.bar, side: 'left' },
    { state: NavigationListCases.persian, side: 'right' },
] as const)('opens a panel under its button at the $side, closes it by Escape, and once the address changed', ({ state, side }) =>
    Effect.gen(function* () {
        const { container } = yield* openCase(state);
        yield* press('button', 'Tools');
        yield* Effect.promise(() => expect.element(findLink('Terrain')).toBeVisible());
        const [button, panel] = [page.getByRole('button', { name: 'Tools' }).element(), container.querySelector(':popover-open')].map((element) => element?.getBoundingClientRect() ?? new DOMRect());
        assert.isAtLeast(panel?.top ?? 0, button?.bottom ?? Infinity);
        assert.closeTo(panel?.[side] ?? 0, button?.[side] ?? Infinity, 1);
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* Effect.promise(() => expect.element(findLink('Terrain')).not.toBeInTheDocument());
        yield* press('button', 'Tools');
        yield* Effect.promise(() => expect.element(findLink('Terrain')).toBeVisible());
        page.getByRole('button', { name: 'Follow' })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true }));
        yield* Effect.promise(() => expect.element(findLink('Terrain')).not.toBeInTheDocument());
    }),
);

it.live(
    'closes a panel once its link to a section of the same page was followed',
    Effect.fnUntraced(function* () {
        yield* openCase(NavigationListCases.bar);
        yield* press('button', 'Tools');
        yield* press('link', 'Downloads');
        yield* Effect.promise(() => expect.element(findLink('Downloads')).not.toBeInTheDocument());
    }),
);

it.live(
    'names the last step of a path as the page shown',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(NavigationListCases.path);
        yield* hasCurrent('Prices', 'page');
        assert.strictEqual(container.querySelectorAll('[aria-current]').length, 1);
    }),
);

it.live(
    'finds a link in a closed group by its name, and says when none has it',
    Effect.fnUntraced(function* () {
        yield* openCase(NavigationListCases.search);
        const search = page.getByRole('searchbox', { name: 'Search' });
        yield* Effect.promise(() => userEvent.type(search, 'bridge'));
        yield* Effect.promise(() => expect.element(findLink('Bridges')).toBeVisible());
        yield* Effect.promise(() => expect.element(findLink('Home')).not.toBeInTheDocument());
        yield* Effect.promise(() => userEvent.fill(search, 'zzz'));
        yield* Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent('No results'));
        yield* Effect.promise(() => userEvent.clear(search));
        yield* Effect.promise(() => expect.element(findLink('Home')).toBeVisible());
    }),
);
