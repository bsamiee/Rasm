// --- [VALUES] --------------------------------------------------------------------------

const ReservedNames = {
    variables: { environment: 'APP_ENVIRONMENT', development: 'APP_DEVELOPMENT', assetsBinding: 'APP_ASSETS_BINDING', identityProvider: 'APP_IDENTITY_PROVIDER', allowedEmails: 'APP_ALLOWED_EMAILS' },
    workerAssets: { binding: 'ASSETS', headers: '_headers' },
    noncePlaceholder: '%CSP_NONCE%',
    clusterObjects: { entityNamespace: 'ClusterEntity', workflowNamespace: 'ClusterWorkflow', queueNamespace: 'ClusterDurableQueue', singletonNamespace: 'ClusterSingleton' },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReservedNames };
