import manifest from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const containerImages = manifest.nx.metadata.docker.images;

// --- [EXPORTS] -------------------------------------------------------------------------

export { containerImages };
