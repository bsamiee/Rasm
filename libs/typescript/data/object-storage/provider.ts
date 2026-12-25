import type { Array, DateTime, Duration, Effect, Stream } from 'effect';
import type { ObjectStorageError } from '#/errors';
import type { ObjectInfo } from '#/object-info';
import type { PresignedUrl } from '#/presigned-url';

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = ObjectStorageError['reason'] & { readonly cause?: unknown; readonly key?: string | undefined };
type Attributes = typeof ObjectInfo.Attributes.Type;
type Condition = { readonly ifMatch?: string; readonly ifNoneMatch?: '*' };

interface Provider {
    // --- [READS]

    readonly head: (key: string) => Effect.Effect<typeof ObjectInfo.Encoded, Failure>;
    readonly get: (
        key: string,
        options: { readonly range?: { readonly start: number; readonly end?: number | undefined }; readonly ifMatch?: string },
    ) => Effect.Effect<{ readonly info: typeof ObjectInfo.Encoded; readonly range?: { readonly start: number; readonly end: number } | undefined; readonly stream: Stream.Stream<Uint8Array, Failure> }, Failure>;
    readonly list: { readonly keys: (prefix: string) => Effect.Effect<readonly string[], Failure> } | { readonly entries: (scope: { readonly prefix?: string; readonly delimiter?: string }, pageSize: number) => Stream.Stream<typeof ObjectInfo.Encoded | string, Failure> };

    // --- [WRITES]

    readonly put: (key: string, stream: Stream.Stream<Uint8Array, Failure>, options: { readonly attributes: Attributes; readonly size?: number | undefined; readonly partSize: number; readonly concurrency: number; readonly condition: Condition }) => Effect.Effect<typeof ObjectInfo.Encoded, Failure>;
    readonly copy?: (sourceKey: string, destinationKey: string, options: { readonly attributes?: Attributes | undefined; readonly condition: Condition }) => Effect.Effect<unknown, Failure>;
    readonly delete: { readonly limit: number; readonly run: (keys: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<unknown, Failure> };
    readonly abortUpload?: (key: string, uploadId: string) => Effect.Effect<unknown, Failure>;

    // --- [SIGNATURES]

    readonly endpoint?: Effect.Effect<URL, Failure> | undefined;
    readonly sign?:
        | {
              readonly maxExpiry: Duration.Duration;
              readonly run: (target: typeof PresignedUrl.Request.Type, options: { readonly attributes: Attributes; readonly size?: number | undefined; readonly overwrite: boolean; readonly signedAt: DateTime.Utc; readonly expiresAt: DateTime.Utc }) => Effect.Effect<Omit<PresignedUrl, 'method'>, Failure>;
          }
        | undefined;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Provider };
