import { Effect, type Record } from 'effect';
import type { App } from '#/app';
import type { Reserved } from '#/app/reserved';

// --- [COMPOSITION] ---------------------------------------------------------------------

const clusterLayers = (namespaces: Record.ReadonlyRecord<keyof typeof Reserved.clusterObjects, DurableObjectNamespace>) => ({
    Queue: () => Effect.promise(() => import('@effect/platform-cloudflare/CloudflarePersistedQueue').then(({ layer }) => layer(namespaces))),
    Workflow: () => Effect.promise(() => import('@effect/platform-cloudflare/CloudflareWorkflowEngine').then(({ layer }) => layer(namespaces))),
    DurableObject: ({ entities }: Parameters<typeof App.Binding.DurableObject>[0]) => Effect.promise(() => import('@effect/platform-cloudflare/CloudflareCluster').then(({ layer }) => layer({ ...namespaces, entities }))),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { clusterLayers };
