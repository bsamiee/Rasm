import { AwsClient } from 'aws4fetch';
import { ByteSize, type Config, Duration, Effect, Option, pipe, Record, Redacted } from 'effect';
import { Hex } from 'effect/encoding';
import { HttpServerRequest, Url } from 'effect/http';
import { encodeKeyPath } from 'partial-content/http';
import { ObjectStorageError } from '#/errors';
import { Presigned } from '#/presigned';
import { Provider } from '#/providers/provider';
import type { ObjectStorage } from '#/storage';

// --- [OPERATIONS] ----------------------------------------------------------------------

const SigV4 = {
    make: (bucket: string, config: Config.Success<typeof ObjectStorage.awsEnvConfig>) => {
        const signer = new AwsClient({
            accessKeyId: Redacted.value(config.accessKeyId),
            secretAccessKey: Redacted.value(config.secretAccessKey),
            service: 's3',
            region: config.region,
            ...config.sessionToken.pipe(
                Option.map((token) => ({ sessionToken: Redacted.value(token) })),
                Option.getOrUndefined,
            ),
        });
        const endpoint = Effect.serviceOption(HttpServerRequest.HttpServerRequest).pipe(
            Effect.flatMap((request) =>
                Effect.fromResult(
                    Url.fromString(
                        Option.getOrElse(config.publicEndpoint, () => config.endpoint),
                        request.pipe(Option.flatMap(HttpServerRequest.toURL), Option.getOrUndefined),
                    ),
                ),
            ),
            Effect.mapError(ObjectStorageError.of({ _tag: 'Unavailable' }, 'endpoint')),
        );
        return {
            endpoint,
            sign: Effect.fnUntraced(function* (target: typeof Presigned.Request.Type, options: NonNullable<Parameters<ObjectStorage['Service']['sign']>[1]>) {
                const [duration, at] = yield* Effect.all([Provider.signExpiry(target.key, options.expiresIn), endpoint]);
                const contentType = Record.getSomes({ 'Content-Type': Option.fromUndefinedOr(options.contentType) });
                const {
                    query = {},
                    headers = {},
                    signed = {},
                }: Partial<Record<'query' | 'headers' | 'signed', Record.ReadonlyRecord<string, string>>> = Presigned.Request.match(target, {
                    GetObject: () => ({}),
                    UploadPart: ({ uploadId, partNumber }) => ({ query: { partNumber: `${partNumber}`, uploadId } }),
                    PutObject: () => ({ headers: { ...contentType, 'If-None-Match': '*' }, signed: Record.getSomes({ 'Content-Length': Option.map(Option.fromUndefinedOr(options.size), (size) => `${ByteSize.toBigInt(size)}`) }) }),
                    CompleteMultipartUpload: ({ uploadId }) => ({ query: { uploadId }, headers: { 'If-None-Match': '*' } }),
                    CreateMultipartUpload: () => ({ query: { uploads: '' }, headers: contentType }),
                    ListParts: ({ uploadId, partNumberMarker }) => ({ query: { uploadId, ...Record.getSomes({ 'part-number-marker': Option.map(Option.fromUndefinedOr(partNumberMarker), (marker) => `${marker}`) }) } }),
                    AbortMultipartUpload: ({ uploadId }) => ({ query: { uploadId } }),
                });
                const path = yield* Effect.try({ try: () => encodeKeyPath(`${bucket}/${target.key}`, { keys: 'verbatim' }), catch: ObjectStorageError.of({ _tag: 'InvalidKey' }, 'sign', target.key) });
                const location = pipe(at, Url.setPathname(`${at.pathname.replace(/\/?$/v, '/')}${path.replaceAll(/[!'\(\)*]/gv, (char) => `%${Hex.encode(char).toUpperCase()}`)}`), Url.setUrlParams({ ...query, 'X-Amz-Expires': `${Math.floor(Duration.toSeconds(duration))}` }));
                const { url } = yield* Effect.tryPromise({ try: () => signer.sign(location, { method: target.method, headers: { ...headers, ...signed }, aws: { signQuery: true, allHeaders: true } }), catch: ObjectStorageError.of({ _tag: 'Unavailable' }, 'sign', target.key) });
                return Presigned.make({ url, headers });
            }),
        };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SigV4 };
