import { executor } from '@rasm/nx/executor';
import { Config, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class StoreCredentials extends Schema.Class<StoreCredentials, { readonly brand: unique symbol }>('StoreCredentials')({
    credential: executor.withDefault(Schema.NonEmptyString, 'CHROME_WEB_STORE_TOKEN', 'Environment variable holding the Chrome Web Store OAuth access token'),
    publisher: executor.withDefault(Schema.NonEmptyString, 'CHROME_WEB_STORE_PUBLISHER', 'Environment variable holding the Chrome Web Store publisher ID'),
}) {
    get config() {
        return Config.all({ publisher: Config.NonEmptyString(this.publisher), token: Config.schema(Schema.Redacted(Schema.NonEmptyString), this.credential) });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { StoreCredentials };
