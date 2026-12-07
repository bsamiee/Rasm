import { Effect, Layer, Predicate, Schema } from 'effect';
import type { Component, Renderer, View } from 'effect/ui';
import { type BrowserHost, HtmlHydrate } from 'effect/ui/html';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface HydrateBaseOptions<Props, EP, RP, V extends View.Elements, RF, Events> {
    readonly container?: Element | string | undefined;
    readonly stateId?: string | undefined;
    readonly props?: Component.PropsInput<Props, EP, RP> | undefined;
    readonly mount?: Omit<BrowserHost.MountOptions<V, RF, Events>, 'key'> | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

const StateSchema = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readState = (stateId = 'state'): Effect.Effect<Renderer.State, HostingError> =>
    Effect.suspend(() => Effect.fromNullishOr(document.getElementById(stateId)?.textContent)).pipe(
        Effect.mapError(HostingError.of({ _tag: 'TemplateMalformed' }, `#${stateId}`)),
        Effect.flatMap((raw) => Schema.decodeEffect(StateSchema)(raw).pipe(Effect.mapError(HostingError.of({ _tag: 'TemplateMalformed' }, `#${stateId}`)))),
    );

const resolveContainer = (target: Element | string = '#app'): Effect.Effect<Element, HostingError> => (Predicate.isString(target) ? Effect.suspend(() => Effect.fromNullishOr(document.querySelector(target))).pipe(Effect.mapError(HostingError.of({ _tag: 'TemplateMalformed' }, target))) : Effect.succeed(target));

const resolveProps = <Props, EProps, EP, RP>(component: { readonly props: Schema.Codec<Props, EProps> }, state: Renderer.State, props: Component.PropsInput<Props, EP, RP> | undefined): Component.PropsInput<Props, EP | Schema.SchemaError, RP> => props ?? HtmlHydrate.decodeProps(component, state);

// --- [COMPOSITION] ---------------------------------------------------------------------

const hydrateLayer = <Name extends string, Props, EProps, Model, Msg, Events, R, V extends View.Elements, L = unknown, RF = never, RP = never, EP = never>(
    component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V> & { readonly props: Schema.Codec<Props, EProps> },
    options: HydrateBaseOptions<Props, EP, RP, V, RF, Events> = {},
) =>
    Effect.all([resolveContainer(options.container), readState(options.stateId)]).pipe(
        Effect.map(([container, state]) => HtmlHydrate.hydrate(component, resolveProps(component, state, options.props), container, state, options.mount)),
        Layer.unwrap,
    );

const hydrateEffect = Effect.fn('hydrate.effect')(function* <Name extends string, Props, EProps, Model, Msg, Events, R, V extends View.Elements, L = unknown, RF = never, RP = never, EP = never>(
    component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V> & { readonly props: Schema.Codec<Props, EProps> },
    options: HydrateBaseOptions<Props, EP, RP, V, RF, Events> = {},
) {
    const [container, state] = yield* Effect.all([resolveContainer(options.container), readState(options.stateId)]);
    return yield* HtmlHydrate.hydrateEffect(component, resolveProps(component, state, options.props), container, state, options.mount);
});

const hydrate = Object.assign(hydrateLayer, { effect: hydrateEffect, readState });

// --- [EXPORTS] -------------------------------------------------------------------------

export { hydrate };
