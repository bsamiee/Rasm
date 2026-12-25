import { assert, it } from '@effect/vitest';
import { Effect, Layer, Schema } from 'effect';
import { Route, Router, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { TestHost } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const PageRoute = Route.union({ Page: Route.make('/') });

const Message = UiSchema.TaggedEnum({ Navigated: { hash: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Page = Html.component({ name: 'Page', model: Schema.Struct({ hashes: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ hashes: [] }),
    update: { Navigated: ($, { hash }) => $.set({ hashes: [...$.model.hashes, hash] }) },
    subscriptions: () => [Router.subscription(PageRoute, PageRoute.Page(), (_, { hash }) => Message.Navigated({ hash }))],
    view: (h, { hashes }) => h.p.children(hashes.join(' ')),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'tells a page of a link to one of its places, followed while the page still starts and after',
    Effect.fnUntraced(
        function* () {
            const { navigate } = yield* Router.Router;
            const root = yield* TestHost.mount(Page, {});
            yield* navigate('/#work');
            yield* TestHost.settle;
            yield* navigate('/#top');
            yield* TestHost.settle;
            assert.strictEqual(root.text(), '#work #top');
        },
        Effect.provide(Layer.provideMerge(Router.memory({ routes: PageRoute, history: Router.memoryHistory('/') }), TestHost.layer())),
    ),
);
