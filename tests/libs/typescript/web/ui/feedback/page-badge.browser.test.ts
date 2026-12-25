import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { PageBadge } from '@rasm/web-ui/feedback/page-badge';
import { Effect, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const Site = Html.component({ name: 'BadgeSite', props: Schema.Struct({ badge: Schema.Union([Schema.Literals(['none', 'attention']), Schema.Int]) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.div.children(PageBadge(h, { badge: h.props.badge, mark: '<svg viewBox="0 0 16 16"><circle cx="8" cy="8" r="8"/></svg>', colors: { light: '#111', dark: '#eee' } })),
});

const picture = () => new DOMParser().parseFromString(decodeURIComponent(document.querySelector<HTMLLinkElement>('link[rel=icon][sizes=any]')?.href.split(',').slice(1).join(',') ?? ''), 'image/svg+xml');

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'draws a count over the mark of the tab, cuts it at its limit, and leaves the plain mark once it is gone',
    Effect.fnUntraced(function* () {
        const app = vi.fn<(count?: number) => Promise<void>>().mockResolvedValue();
        Object.defineProperty(navigator, 'setAppBadge', { value: app, configurable: true });
        yield* Effect.addFinalizer(() => Effect.sync(() => Reflect.deleteProperty(navigator, 'setAppBadge')));
        const container = yield* attachElement('main');
        const root = yield* BrowserHost.mountEffect(Site, { badge: 7 }, container);
        const reads = (text: string | undefined) => Effect.promise(() => vi.waitUntil(() => picture().querySelector('svg > mask > text')?.textContent === text && picture().querySelector('parsererror') === null));
        yield* reads('7');
        root.setProps({ badge: 140 });
        yield* reads('99+');
        root.setProps({ badge: 'attention' });
        yield* reads('');
        root.setProps({ badge: 'none' });
        yield* reads(undefined);

        assert.isNotNull(picture().querySelector('circle'));
        yield* Effect.promise(() => vi.waitUntil(() => app.mock.lastCall?.[0] === 0));
        assert.includeDeepMembers(app.mock.calls, [[140], [undefined], [0]]);
    }),
);
