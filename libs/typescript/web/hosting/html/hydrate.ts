import { Effect, Function, Option, Predicate, Schema } from 'effect';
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
    const stateNode = `#${stateId}`;
    const [root, state] = yield* Effect.all([
        Predicate.isString(container) ? Effect.suspend(() => Effect.fromOption(Option.fromNullishOr(document.querySelector(container)), HostingError.from({ _tag: 'Missing' }, container))) : Effect.succeed(container),
        Effect.suspend(() => Effect.fromOption(Option.fromNullishOr(document.getElementById(stateId)?.textContent), HostingError.from({ _tag: 'Missing' }, stateNode))).pipe(Effect.flatMap(Function.flow(Schema.decodeEffect(StateSchema), Effect.mapError(HostingError.from({ _tag: 'Invalid' }, stateNode))))),
    ]);
    const resolved: Component.PropsInput<Props, EP | Schema.SchemaError, RP> = props ?? HtmlHydrate.decodeProps(component, state);
    return yield* HtmlHydrate.hydrateEffect(component, resolved, root, state, mount);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hydrate };
