import { Context, Schema } from 'effect';
import { UrlParams } from 'effect/http';
import { HttpApiError, HttpApiMiddleware } from 'effect/http-api';

// --- [CONSTANTS] -----------------------------------------------------------------------

const paths = { signIn: '/signin', signOut: '/signout' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const User = Schema.Struct({
    id: Schema.NonEmptyString,
    email: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    name: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
});

// --- [SERVICES] ------------------------------------------------------------------------

class CurrentUser extends Context.Service<CurrentUser, typeof User.Type>()('@rasm/web-hosting/session/CurrentUser') {}

class RequireSignedIn extends HttpApiMiddleware.Service<RequireSignedIn, { provides: CurrentUser }>()('@rasm/web-hosting/session/RequireSignedIn', {
    error: [HttpApiError.UnauthorizedNoContent, HttpApiError.ForbiddenNoContent, HttpApiError.ServiceUnavailableNoContent],
}) {}

class RequireAllowed extends HttpApiMiddleware.Service<RequireAllowed, { provides: CurrentUser }>()('@rasm/web-hosting/session/RequireAllowed', {
    error: [HttpApiError.UnauthorizedNoContent, HttpApiError.ForbiddenNoContent, HttpApiError.ServiceUnavailableNoContent],
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Session = Object.assign(Schema.Literals(['signedOut', 'signedIn', 'allowed']), {
    User,
    CurrentUser,
    RequireSignedIn,
    RequireAllowed,
    paths,
    signIn: (target?: string) => (target === undefined ? paths.signIn : `${paths.signIn}?${UrlParams.toString(UrlParams.fromInput({ return_to: target }))}`),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Session };
