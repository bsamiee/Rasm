import { layer as clusterLayer } from '@effect/platform-cloudflare/CloudflareCluster';
import { layer as persistedQueueLayer } from '@effect/platform-cloudflare/CloudflarePersistedQueue';
import { layer as workflowEngineLayer } from '@effect/platform-cloudflare/CloudflareWorkflowEngine';
import { Match, type Predicate, type Record } from 'effect';
import type { App } from '#/app';

// --- [COMPOSITION] ---------------------------------------------------------------------

const clusterLayers = (binding: Predicate.Refinement.Out<typeof App.clustered>, namespaces: Record.ReadonlyRecord<keyof typeof App.clusterObjects, DurableObjectNamespace>) =>
    Match.valueTags(binding, {
        Queue: () => persistedQueueLayer(namespaces),
        Workflow: () => workflowEngineLayer(namespaces),
        DurableObject: ({ entities }) => clusterLayer({ ...namespaces, entities }),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { clusterLayers };
