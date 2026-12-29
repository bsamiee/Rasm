import metadata from '#/package.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const ROOT = new URL('.', import.meta.url);
const PAGES = new URL(`blob/${metadata.name}@${metadata.version}/${metadata.repository.directory}/`, metadata.repository.url.replace(/^git\+(?<origin>.+)\.git$/v, '$<origin>/'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = { namespace: metadata.name.slice('oxlint-plugin-'.length), page: (module: string, rule: string): string => new URL(new URL(`${rule}.md`, module).href.slice(ROOT.href.length), PAGES).href };

// --- [EXPORTS] -------------------------------------------------------------------------

export { manifest };
