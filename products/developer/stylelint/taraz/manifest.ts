import { createRequire } from 'node:module';
import { Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const require = createRequire(import.meta.url);
const { name, version, repository } = Schema.decodeUnknownSync(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString, repository: Schema.Struct({ url: Schema.NonEmptyString, directory: Schema.NonEmptyString }) }))(require('#/package.json'));
const PAGES = new URL(`blob/${name}@${version}/${repository.directory}/rules/`, repository.url.replace(/^git\+(?<origin>.+)\.git$/u, '$<origin>/'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const manifest = {
    namespace: name.slice('stylelint-'.length),
    page: (rule: string): string => new URL(`${rule}.md`, PAGES).href,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { manifest };
