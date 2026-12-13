import { readFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Manifest extends Schema.Class<Manifest>('Manifest')({
    name: Schema.TemplateLiteralParser(['stylelint-', Schema.String]),
    version: Schema.String,
    repository: Schema.Struct({ url: Schema.TemplateLiteralParser(['git+', Schema.String, '.git']), directory: Schema.String }),
}) {
    get namespace(): string {
        return this.name[1];
    }

    page(rule: string): string {
        return `${this.repository.url[1]}/blob/${this.name.join('')}@${this.version}/${this.repository.directory}/rules/${rule}.md`;
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const manifest = Option.fromNullishOr(findPackageJSON(import.meta.url)).pipe(
    Option.map((path) => readFileSync(path, 'utf8')),
    Option.getOrThrow,
    Schema.decodeUnknownSync(Schema.fromJsonString(Manifest)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { manifest };
