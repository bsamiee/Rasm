import { Identity } from '@rasm/web-hosting/identity';
import { Effect, Equal, Layer } from 'effect';
import { HttpApiError } from 'effect/http-api';
import { Owner } from '#/model/api';

// --- [OPERATIONS] ----------------------------------------------------------------------

const authorize = Effect.filterOrFail(Identity.session, Equal.equals('allowed'), () => HttpApiError.Forbidden.make());

// --- [COMPOSITION] ---------------------------------------------------------------------

const OwnerAccount = {
    authorize,
    middleware: Layer.effect(
        Owner,
        Effect.gen(function* () {
            const identity = yield* Identity;
            return (effect): ReturnType<typeof Owner.Service> => Identity.sameOrigin.pipe(Effect.andThen(authorize), Effect.provideService(Identity, identity), Effect.andThen(effect), Effect.map(Identity.noStore));
        }),
    ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OwnerAccount };
