import { readZipEntry } from '@rasm/nx/zip';
import { Array, Effect, Order, Schema } from 'effect';
import { ChromeError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

class Manifest extends Schema.Class<Manifest, { readonly brand: unique symbol }>('Manifest')({
    manifest_version: Schema.Literal(3),
    version: Schema.String.check(
        Schema.isPattern(/^\d+(?:\.\d+){0,3}$/u),
        Schema.makeFilter((version: string) => version.split('.').every((part) => Number(part) <= 65_535)),
    ),
    version_name: Schema.optionalKey(Schema.String),
    icons: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
}) {
    static readonly file = 'manifest.json';
    static readonly order = Order.mapInput(Array.makeOrder(Order.Number), (version: string) => Array.pad(version.split('.').map(Number), 4, 0));
    static readonly #decode = Schema.decodeEffect(Schema.fromJsonString(Manifest));
    static readonly decode = (text: string, file: string) => Manifest.#decode(text).pipe(Effect.mapError(ChromeError.of({ _tag: 'Undecodable' }, file)));
    static readonly read = (archive: string) => Effect.flatMap(readZipEntry(archive, Manifest.file), (bytes) => Manifest.decode(new TextDecoder().decode(bytes), `${archive}/${Manifest.file}`));
    get display() {
        return this.version_name ?? this.version;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest };
