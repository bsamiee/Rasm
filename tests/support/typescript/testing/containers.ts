import manifest from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const containers = manifest.nx.metadata.docker.images;

// --- [EXPORTS] -------------------------------------------------------------------------

export { containers };
