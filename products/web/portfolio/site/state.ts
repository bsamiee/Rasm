import { Session } from '@rasm/web-hosting/auth/session';
import { Schema } from 'effect';
import { Component, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { PortfolioData } from '#/model/portfolio';

// --- [CONSTANTS] -----------------------------------------------------------------------

const edit = { name: 'edit', value: 'true' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const DialogPhase = Schema.Literals(['idle', 'open', 'closed']);

const Shared = Schema.Struct({
    published: PortfolioData,
    session: Session,
    reducedMotion: Schema.Boolean,
});

const SharedMessage = UiSchema.TaggedEnum({
    PublishedRevised: { published: PortfolioData },
    SetPreview: { preview: Schema.NullOr(PortfolioData) },
    ClosedEditor: {},
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const key = Component.sharedKey({
    name: 'Site',
    schema: Shared,
    message: SharedMessage,
    receives: ['PublishedRevised', 'SetPreview', 'ClosedEditor'],
});

const Provider = Html.component({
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
});

const SiteState = { edit, DialogPhase, Shared, SharedMessage, key, Provider } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteState };
