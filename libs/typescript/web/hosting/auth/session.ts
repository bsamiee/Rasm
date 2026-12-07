import { Context, Schema } from 'effect';
import { UrlParams } from 'effect/http';
import { HttpApiError, HttpApiMiddleware } from 'effect/http-api';

// --- [TYPES] ---------------------------------------------------------------------------

type Session = typeof Session.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PATHS = { signIn: '/signin', signOut: '/signout' } as const;
const AUTH_ERRORS = [HttpApiError.UnauthorizedNoContent, HttpApiError.ForbiddenNoContent, HttpApiError.ServiceUnavailableNoContent] as const;

// --- [MODELS] --------------------------------------------------------------------------

class User extends Schema.Opaque<User>()(
    Schema.Struct({
        id: Schema.NonEmptyString,
        email: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
        name: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    }),
) {}
const ReturnTo = Schema.Struct({ return_to: Schema.NonEmptyString });

// --- [SERVICES] ------------------------------------------------------------------------

class CurrentUser extends Context.Service<CurrentUser, User>()('@rasm/web-hosting/auth/session/CurrentUser') {}

class RequireSignedIn extends HttpApiMiddleware.Service<RequireSignedIn, { provides: CurrentUser }>()('@rasm/web-hosting/auth/session/RequireSignedIn', {
    error: AUTH_ERRORS,
}) {}

class RequireAllowed extends HttpApiMiddleware.Service<RequireAllowed, { provides: CurrentUser }>()('@rasm/web-hosting/auth/session/RequireAllowed', {
    error: AUTH_ERRORS,
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Session = Object.assign(Schema.Literals(['signedOut', 'signedIn', 'allowed']), {
    User,
    ReturnTo,
    CurrentUser,
    RequireSignedIn,
    RequireAllowed,
    paths: PATHS,
    signIn: (target?: string) => (target === undefined || target === '' ? PATHS.signIn : `${PATHS.signIn}?${UrlParams.toString({ return_to: target })}`),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Session };
