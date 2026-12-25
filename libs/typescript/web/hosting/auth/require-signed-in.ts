import { HttpApiError, HttpApiMiddleware } from 'effect/http-api';
import type { CurrentUser } from '#/auth/current-user';

// --- [TYPES] ---------------------------------------------------------------------------

class RequireSignedIn extends HttpApiMiddleware.Service<RequireSignedIn, { provides: CurrentUser }>()('@rasm/web-hosting/auth/require-signed-in/RequireSignedIn', { error: [HttpApiError.UnauthorizedNoContent, HttpApiError.ForbiddenNoContent, HttpApiError.ServiceUnavailableNoContent] }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RequireSignedIn };
