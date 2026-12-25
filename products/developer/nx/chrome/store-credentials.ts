import { Config, Effect, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const variable = (description: string, name: string) => Schema.NonEmptyString.annotate({ description, default: name }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(name)));

class StoreCredentials extends Schema.Class<StoreCredentials, { readonly brand: unique symbol }>('StoreCredentials')({
    credential: variable('Environment variable holding the Chrome Web Store OAuth access token', 'CHROME_WEB_STORE_TOKEN'),
    publisher: variable('Environment variable holding the Chrome Web Store publisher ID', 'CHROME_WEB_STORE_PUBLISHER'),
}) {
    get config() {
        return Config.all({ publisher: Config.NonEmptyString(this.publisher), token: Config.schema(Schema.Redacted(Schema.NonEmptyString), this.credential) });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { StoreCredentials };
