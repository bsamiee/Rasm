import packageManifest from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const { name, version, repository } = packageManifest;
const PAGES = new URL(`blob/${name}@${version}/${repository.directory}/rules/`, repository.url.replace(/^git\+(?<origin>.+)\.git$/u, '$<origin>/'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const manifest = {
    namespace: name.slice('stylelint-'.length),
    page: (rule: string): string => new URL(`${rule}.md`, PAGES).href,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { manifest };
