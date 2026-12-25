import { HttpApiError, HttpApiMiddleware } from 'effect/http-api';
import type { CurrentUser } from '#/auth/current-user';

// --- [TYPES] ---------------------------------------------------------------------------

class RequireAllowed extends HttpApiMiddleware.Service<RequireAllowed, { provides: CurrentUser }>()('@rasm/web-hosting/auth/require-allowed/RequireAllowed', { error: [HttpApiError.UnauthorizedNoContent, HttpApiError.ForbiddenNoContent, HttpApiError.ServiceUnavailableNoContent] }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RequireAllowed };
