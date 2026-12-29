import { layer } from '@effect/platform-node/NodeServices';
import { UxpHost } from '@rasm/uxp/host';
import { type Context, type Effect, Layer, type Scope } from 'effect';
import { fakeHostObject } from '#/fake-host-object';

// --- [COMPOSITION] ---------------------------------------------------------------------

const platform = Layer.merge(Layer.succeed(UxpHost, { uxp: fakeHostObject<UxpHost['Service']['uxp']>({}) }), layer);

const fakeUxpHost = { platform, application: <I, S, A, E, R>(fake: Context.Key<I, S> & { readonly make: Effect.Effect<S, never, Scope.Scope> }, application: Layer.Layer<A, E, R>) => application.pipe(Layer.provideMerge(Layer.merge(Layer.effect(fake, fake.make), platform))) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { fakeUxpHost };
