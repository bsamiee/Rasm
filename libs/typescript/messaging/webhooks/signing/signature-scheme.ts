import type { HttpError } from '@rasm/http/errors';
import type { Array, Cause, Duration, Effect } from 'effect';
import type { CryptoError } from 'effect/crypto';
import type { HttpClientRequest, HttpServerError, HttpServerRequest } from 'effect/http';
import type { JoseError } from 'effect/jose';

// --- [TYPES] ---------------------------------------------------------------------------

interface SignatureScheme<K = never, out R = unknown> {
    loadSigner(
        secrets: Array.NonEmptyReadonlyArray<NoInfer<K>>,
    ): Effect.Effect<
        {
            readonly sign: (request: HttpClientRequest.HttpClientRequest, options: { readonly nonce: string }) => Effect.Effect<HttpClientRequest.HttpClientRequest, CryptoError.CryptoError | Cause.IllegalArgumentError>;
            readonly verifyChallenge?: ((challenge: string, answer: string) => Effect.Effect<boolean, CryptoError.CryptoError>) | undefined;
        },
        CryptoError.CryptoError,
        R
    >;

    loadVerifier(
        secrets: Array.NonEmptyReadonlyArray<K>,
    ): Effect.Effect<
        {
            readonly verify: (
                request: HttpServerRequest.HttpServerRequest,
                options?: { readonly tolerance?: Duration.Duration | undefined },
            ) => Effect.Effect<
                { readonly parameters: { readonly nonce?: string | undefined }; readonly signedContent?: Uint8Array | undefined; readonly unsignedId?: string | undefined; readonly credentialInUrl?: boolean | undefined },
                HttpError | CryptoError.CryptoError | HttpServerError.HttpServerError | JoseError.JoseError
            >;
            readonly answerChallenge?: ((challenge: string) => Effect.Effect<string, CryptoError.CryptoError>) | undefined;
        },
        CryptoError.CryptoError,
        R
    >;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export type { SignatureScheme };
