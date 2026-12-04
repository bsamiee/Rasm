import { Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const paths = { signin: '/signin', signout: '/signout' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ReturnTo = Schema.Struct({ return_to: Schema.String });
const Session = Object.assign(Schema.Literals(['signedOut', 'signedIn', 'allowed']), {
    paths,
    ReturnTo,
    signIn: (target?: string) => (target === undefined ? paths.signin : `${paths.signin}?${new URLSearchParams(ReturnTo.make({ return_to: target })).toString()}`),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Session };
