import metadata from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAGES = new URL(`blob/${metadata.name}@${metadata.version}/${metadata.repository.directory}/`, metadata.repository.url.replace(/^git\+(?<origin>.+)\.git$/v, '$<origin>/'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const manifest = { namespace: metadata.name.replace(/^oxlint-plugin-/v, ''), page: (rule: string): string => new URL(`${rule}.md`, PAGES).href };

// --- [EXPORTS] -------------------------------------------------------------------------

export { manifest };
