import { Effect, Match, type Predicate, type Record } from 'effect';
import type { App } from '#/app';

// --- [COMPOSITION] ---------------------------------------------------------------------

const clusterLayers = (binding: Predicate.Refinement.Out<typeof App.clustered>, namespaces: Record.ReadonlyRecord<keyof typeof App.clusterObjects, DurableObjectNamespace>) =>
    Match.valueTags(binding, {
        Queue: () => Effect.promise(() => import('@effect/platform-cloudflare/CloudflarePersistedQueue').then(({ layer }) => layer(namespaces))),
        Workflow: () => Effect.promise(() => import('@effect/platform-cloudflare/CloudflareWorkflowEngine').then(({ layer }) => layer(namespaces))),
        DurableObject: ({ entities }) => Effect.promise(() => import('@effect/platform-cloudflare/CloudflareCluster').then(({ layer }) => layer({ ...namespaces, entities }))),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { clusterLayers };
