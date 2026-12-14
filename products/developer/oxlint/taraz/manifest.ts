import { ok } from 'node:assert/strict';
import { createRequire } from 'node:module';

// --- [CONSTANTS] -----------------------------------------------------------------------

const require = createRequire(import.meta.url);
const pkg: unknown = require('#/package.json');
ok(typeof pkg === 'object' && pkg !== null && 'name' in pkg && 'version' in pkg && 'repository' in pkg);
const { name, version, repository } = pkg;
ok(typeof name === 'string' && typeof version === 'string' && typeof repository === 'object' && repository !== null && 'url' in repository && 'directory' in repository);
const { url, directory } = repository;
ok(typeof url === 'string' && typeof directory === 'string');

const PAGES = new URL(`blob/${name}@${version}/${directory}/`, url.replace(/^git\+(?<origin>.+)\.git$/u, '$<origin>/'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const manifest = {
    namespace: name.replace(/^oxlint-plugin-/u, ''),
    page: (rule: string): string => new URL(`${rule}.md`, PAGES).href,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { manifest };
