import metadata from '#/package.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const PAGES = new URL(`blob/${metadata.name}@${metadata.version}/${metadata.repository.directory}/rules/`, metadata.repository.url.replace(/^git\+(?<origin>.+)\.git$/v, '$<origin>/'));
const manifest = { namespace: metadata.name.slice('stylelint-'.length), page: (rule: string): string => new URL(`${rule}.md`, PAGES).href };

// --- [EXPORTS] -------------------------------------------------------------------------

export { manifest };
