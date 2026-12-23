import manifest from '#/package.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const containerImages = manifest.nx.metadata.docker.images;

// --- [EXPORTS] -------------------------------------------------------------------------

export { containerImages };
