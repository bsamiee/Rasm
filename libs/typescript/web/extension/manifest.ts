import { Array, Effect, Order, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionManifest extends Schema.Class<ExtensionManifest, { readonly brand: unique symbol }>('ExtensionManifest')({
    manifest_version: Schema.Literal(3),
    version: Schema.String.check(
        Schema.isPattern(/^(?:0|[1-9]\d*)(?:\.(?:0|[1-9]\d*)){0,3}$/v),
        Schema.isPattern(/[1-9]/v),
        Schema.makeFilter((version: string) => version.split('.').every((part) => Number(part) <= 65_535)),
    ),
    version_name: Schema.optionalKey(Schema.String),
    icons: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
}) {
    static readonly file = 'manifest.json';
    static readonly Json = Schema.fromJsonString(ExtensionManifest);
    static readonly versionOrder = Order.mapInput(Array.makeOrder(Order.Number), (version: string) => Array.pad(version.split('.').map(Number), 4, 0));

    get displayVersion() {
        return this.version_name ?? this.version;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionManifest };
