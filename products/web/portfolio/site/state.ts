import { Session } from '@rasm/web-hosting/auth/session';
import { Schema } from 'effect';
import { Component, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Portfolio } from '#/model/portfolio';

// --- [MODELS] --------------------------------------------------------------------------

class Bootstrap extends Schema.Opaque<Bootstrap>()(Schema.Struct({ published: Portfolio.Data, session: Session.State })) {}

const Shared = Schema.Struct({ ...Bootstrap.fields, reducedMotion: Schema.Boolean });

const SharedMessage = UiSchema.TaggedEnum({
    PublishedRevised: { published: Portfolio.Data },
    SetPreview: { preview: Schema.NullOr(Portfolio.Data) },
    ClosedEditor: {},
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const key = Component.sharedKey({
    name: 'Site',
    schema: Shared,
    message: SharedMessage,
    receives: ['PublishedRevised', 'SetPreview', 'ClosedEditor'],
});

const SiteState = {
    Bootstrap,
    DialogPhase: Schema.Literals(['idle', 'open', 'closed']),
    Editing: Schema.Struct({ edit: Schema.Literal('true') }).pipe(Schema.fromURLSearchParams),
    Shared,
    SharedMessage,
    key,
    Provider: Html.component({
        name: 'Site',
        props: Shared,
        model: Schema.Struct({}),
        message: SharedMessage,
        events: SharedMessage,
        shares: {
            key,
            schema: Shared,
            value: ({ props }) => props,
            receives: ['PublishedRevised', 'SetPreview', 'ClosedEditor'],
        },
    }).make({
        init: () => ({}),
        update: {
            PublishedRevised: ($, message) => $.set($.model).emit(message),
            SetPreview: ($, message) => $.set($.model).emit(message),
            ClosedEditor: ($) => $.set($.model).emit(SharedMessage.ClosedEditor()),
        },
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteState };
