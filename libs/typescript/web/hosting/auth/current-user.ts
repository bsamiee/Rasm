import { Context, Schema } from 'effect';
import { HttpApiError, HttpApiMiddleware } from 'effect/http-api';

// --- [CONSTANTS] -----------------------------------------------------------------------

const AUTH_ERRORS = [HttpApiError.UnauthorizedNoContent, HttpApiError.ForbiddenNoContent, HttpApiError.ServiceUnavailableNoContent] as const;

// --- [MODELS] --------------------------------------------------------------------------

class User extends Schema.Opaque<User>()(
    Schema.Struct({
        id: Schema.NonEmptyString,
        email: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
        name: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

class RequireSignedIn extends HttpApiMiddleware.Service<RequireSignedIn, { provides: CurrentUser }>()('@rasm/web-hosting/auth/current-user/RequireSignedIn', {
    error: AUTH_ERRORS,
}) {}

class RequireAllowed extends HttpApiMiddleware.Service<RequireAllowed, { provides: CurrentUser }>()('@rasm/web-hosting/auth/current-user/RequireAllowed', {
    error: AUTH_ERRORS,
}) {}

class CurrentUser extends Context.Service<CurrentUser, User>()('@rasm/web-hosting/auth/current-user/CurrentUser') {
    // --- [MODELS]

    static readonly User = User;

    // --- [MIDDLEWARE]

    static readonly RequireSignedIn = RequireSignedIn;
    static readonly RequireAllowed = RequireAllowed;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CurrentUser };
