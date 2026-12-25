import { Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const outsideNames = /^\.{0,2}$|[\0\/:]/v;

// --- [TYPES] ---------------------------------------------------------------------------

class FilePromise extends Schema.Class<FilePromise, { readonly brand: unique symbol }>('FilePromise')({ name: Schema.String.check(Schema.makeFilter((name) => !outsideNames.test(name) || 'Expected the name of one file, without a folder or a colon')), type: Schema.NonEmptyString, url: Schema.NonEmptyString }) {
    data(base: string): Readonly<Record<string, string>> {
        const { href } = new URL(this.url, base);
        return { DownloadURL: `${this.type}:${this.name}:${href}`, 'text/uri-list': href, 'text/plain': href };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FilePromise };
