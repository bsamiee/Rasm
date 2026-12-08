import { Effect, Predicate, Schema } from 'effect';
import type { Component, View } from 'effect/ui';
import { type BrowserHost, HtmlHydrate } from 'effect/ui/html';
import { HostingError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const StateSchema = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const hydrate = Effect.fn('hydrate')(function* <Name extends string, Props, EProps, Model, Msg, Events, R, V extends View.Elements, L = unknown, RF = never, RP = never, EP = never>(
    component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V> & { readonly props: Schema.Codec<Props, EProps> },
    {
        container = '#app',
        stateId = 'state',
        props,
        mount,
    }: {
        readonly container?: Element | string | undefined;
        readonly stateId?: string | undefined;
        readonly props?: Component.PropsInput<Props, EP, RP> | undefined;
        readonly mount?: Omit<BrowserHost.MountOptions<V, RF, Events>, 'key'> | undefined;
    } = {},
) {
    const [root, state] = yield* Effect.all([
        Predicate.isString(container) ? Effect.suspend(() => Effect.fromNullishOr(document.querySelector(container))).pipe(Effect.mapError(HostingError.of({ _tag: 'Invalid' }, container))) : Effect.succeed(container),
        Effect.suspend(() => Effect.fromNullishOr(document.getElementById(stateId)?.textContent)).pipe(Effect.flatMap(Schema.decodeEffect(StateSchema)), Effect.mapError(HostingError.of({ _tag: 'Invalid' }, `#${stateId}`))),
    ]);
    const resolved: Component.PropsInput<Props, EP | Schema.SchemaError, RP> = props ?? HtmlHydrate.decodeProps(component, state);
    return yield* HtmlHydrate.hydrateEffect(component, resolved, root, state, mount);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hydrate };
