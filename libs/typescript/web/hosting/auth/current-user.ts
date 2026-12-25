import { Context, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const User = Schema.Struct({ id: Schema.NonEmptyString, email: Schema.OptionFromOptionalKey(Schema.NonEmptyString), name: Schema.OptionFromOptionalKey(Schema.NonEmptyString) });

class CurrentUser extends Context.Service<CurrentUser, typeof User.Type>()('@rasm/web-hosting/auth/current-user/CurrentUser') {
    static readonly User = User;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CurrentUser };
