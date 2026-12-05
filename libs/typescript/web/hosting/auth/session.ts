import { Context, Schema, String } from 'effect';
import { UrlParams } from 'effect/http';
import { HttpApiError, HttpApiMiddleware } from 'effect/http-api';

// --- [TYPES] ---------------------------------------------------------------------------

type Session = typeof Session.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const paths = { signIn: '/signin', signOut: '/signout' } as const;
const authErrors = [HttpApiError.UnauthorizedNoContent, HttpApiError.ForbiddenNoContent, HttpApiError.ServiceUnavailableNoContent] as const;

// --- [MODELS] --------------------------------------------------------------------------

const User = Schema.Struct({
    id: Schema.NonEmptyString,
    email: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    name: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
});
const ReturnTo = Schema.Struct({ return_to: Schema.NonEmptyString });

// --- [SERVICES] ------------------------------------------------------------------------

class CurrentUser extends Context.Service<CurrentUser, typeof User.Type>()('@rasm/web-hosting/auth/session/CurrentUser') {}

class RequireSignedIn extends HttpApiMiddleware.Service<RequireSignedIn, { provides: CurrentUser }>()('@rasm/web-hosting/auth/session/RequireSignedIn', {
    error: authErrors,
}) {}

class RequireAllowed extends HttpApiMiddleware.Service<RequireAllowed, { provides: CurrentUser }>()('@rasm/web-hosting/auth/session/RequireAllowed', {
    error: authErrors,
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Session = Object.assign(Schema.Literals(['signedOut', 'signedIn', 'allowed']), {
    User,
    ReturnTo,
    CurrentUser,
    RequireSignedIn,
    RequireAllowed,
    paths,
    signIn: (target?: string) => (target === undefined || !String.isNonEmpty(target) ? paths.signIn : `${paths.signIn}?${UrlParams.toString({ return_to: target })}`),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Session };
