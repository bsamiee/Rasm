import type { App } from '#/app';

// --- [TYPES] ---------------------------------------------------------------------------

type Tag = App['env'][string]['_tag'];

// --- [VALUES] --------------------------------------------------------------------------

const clustered: ReadonlySet<Tag> = new Set(['Queue', 'Workflow', 'DurableObject'] as const);
const stored: ReadonlySet<Tag> = new Set([...clustered, 'Sqlite', 'Kv'] as const);

const Reserved = {
    variables: { environment: 'APP_ENVIRONMENT', development: 'APP_DEVELOPMENT', assetsBinding: 'APP_ASSETS_BINDING', identityProvider: 'APP_IDENTITY_PROVIDER', allowedEmails: 'APP_ALLOWED_EMAILS' },
    workerAssets: { binding: 'ASSETS', headers: '_headers' },
    noncePlaceholder: '%CSP_NONCE%',
    clusterObjects: { entityNamespace: 'ClusterEntity', workflowNamespace: 'ClusterWorkflow', queueNamespace: 'ClusterDurableQueue', singletonNamespace: 'ClusterSingleton' },
    isClustered: ({ _tag }: App['env'][string]) => clustered.has(_tag),
    isStored: ({ _tag }: App['env'][string]) => stored.has(_tag),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reserved };
