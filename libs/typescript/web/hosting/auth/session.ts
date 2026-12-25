import { Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const paths = { signIn: '/signin', signOut: '/signout' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const ReturnTo = Schema.Struct({ return_to: Schema.NonEmptyString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Session = { State: Schema.Literals(['signedOut', 'signedIn', 'allowed']), ReturnTo, paths, signInHref: (target?: string) => (target === undefined ? paths.signIn : `${paths.signIn}?${new URLSearchParams({ return_to: target } satisfies typeof ReturnTo.Type)}`) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Session };
