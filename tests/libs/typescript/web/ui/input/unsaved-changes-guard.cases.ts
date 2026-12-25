import { UnsavedChangesGuard } from '@rasm/web-ui/input/unsaved-changes-guard';
import { Overlay } from '@rasm/web-ui/overlay';
import { Effect, Layer, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Command, Route, Router, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';
import { Page, SaveOrder } from '#/input/schema-form.cases';

// --- [TYPES] ---------------------------------------------------------------------------

const AppRoute = Route.union({ Order: Route.make('/'), Members: Route.make('/members') });

const Message = UiSchema.TaggedEnum({ RequestedMembers: {}, Navigated: { route: AppRoute } });

// --- [FIXTURES] ------------------------------------------------------------------------

const App = Html.component({ name: 'App', model: Schema.Struct({ route: AppRoute }), message: Message }).make({
    init: () => ({ route: AppRoute.Order() }),
    update: { RequestedMembers: ($) => $.run(Router.push(AppRoute, AppRoute.Members()).pipe(Command.asNoop)), Navigated: ($, { route }) => $.set({ route }) },
    subscriptions: ({ model }) => [Router.subscription(AppRoute, model.route, (route) => Message.Navigated({ route }))],
    view: (h, { route }) => h.div.children(Button(h, { onPress: Message.RequestedMembers() }).children('Members'), AppRoute.match(route, { Order: () => Page(h, { key: 'order', props: { commit: 'submit' } }), Members: () => h.h1.children('Members page') }), Overlay(h, {}), UnsavedChangesGuard(h, {})),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnsavedChangesGuardCases = Case.make(App, { order: { props: {}, layer: Layer.mergeAll(AtomRegistry.layer, SaveOrder.layer, Layer.unwrap(Effect.sync(() => Router.memory({ routes: AppRoute, history: Router.memoryHistory('/') })))) } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnsavedChangesGuardCases };
