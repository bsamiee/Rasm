import manifest from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const containers = {
    ...manifest.nx.metadata.docker.images,
    ssh: { image: 'rasm/test-ssh', context: new URL('../../libs/typescript/network/ssh/', import.meta.url) },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { containers };
