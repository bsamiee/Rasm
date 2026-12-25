import { type Duration, Layer, LayerMap } from 'effect';
import { Chat, type ChatAdapter } from 'effect/chat';

// --- [OPERATIONS] ----------------------------------------------------------------------

const tenantLayerMap = <Tenant, S, E, R>(adapter: (tenant: Tenant) => Layer.Layer<S, E, R | ChatAdapter.Registry>, options?: { readonly idleTimeToLive?: Duration.Input | ((tenant: Tenant) => Duration.Input) | undefined; readonly preloadKeys?: Iterable<Tenant> | undefined }) =>
    LayerMap.make((tenant: Tenant) => Layer.provideMerge(adapter(tenant), Layer.fresh(Chat.layer)), options);

// --- [EXPORTS] -------------------------------------------------------------------------

export { tenantLayerMap };
