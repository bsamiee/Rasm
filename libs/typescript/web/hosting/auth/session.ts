import { Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const paths = { signIn: '/signin', signOut: '/signout' } as const;

// --- [MODELS] --------------------------------------------------------------------------

class ReturnTo extends Schema.Opaque<ReturnTo>()(Schema.Struct({ return_to: Schema.NonEmptyString })) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Session = {
    State: Schema.Literals(['signedOut', 'signedIn', 'allowed']),
    ReturnTo,
    paths,
    signIn: (target?: string) => (target === undefined ? paths.signIn : `${paths.signIn}?${new URLSearchParams({ return_to: target } satisfies ReturnTo)}`),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Session };
