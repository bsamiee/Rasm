import { AwsV4Signer } from 'aws4fetch';
import { Config, Data, DateTime, Duration, Effect, Option, pipe, type Record, Redacted } from 'effect';
import { Hex } from 'effect/encoding';
import { HttpServerRequest, Url, type UrlParams } from 'effect/http';
import { encodeKeyPath } from 'partial-content/http';
import { ObjectInfo } from '#/object-info';
import { PresignedUrl } from '#/presigned-url';
import type { Provider } from '#/provider';

// --- [TYPES] ---------------------------------------------------------------------------

type Credentials = { readonly accessKeyId: Redacted.Redacted; readonly secretAccessKey: Redacted.Redacted; readonly sessionToken?: Redacted.Redacted | undefined };

class SignatureV4 extends Data.Class<{
    readonly bucket: string;
    readonly region: string;
    readonly endpoint: string;
    readonly publicEndpoint?: string | undefined;
    readonly forcePathStyle?: boolean | undefined;
    readonly credentials: Credentials | Effect.Effect<Credentials, Effect.Error<NonNullable<Provider['endpoint']>>>;
}> {
    static readonly environment = {
        region: Config.NonEmptyString('AWS_REGION'),
        endpoint: Config.NonEmptyString('AWS_ENDPOINT_URL_S3'),
        credentials: Config.all({ accessKeyId: Config.Redacted('AWS_ACCESS_KEY_ID'), secretAccessKey: Config.Redacted('AWS_SECRET_ACCESS_KEY'), sessionToken: Config.withDefault(Config.Redacted('AWS_SESSION_TOKEN'), undefined) }),
    };

    readonly #signingKeys = new Map<string, ArrayBuffer>();

    readonly bucketUrl: NonNullable<Provider['endpoint']> = Effect.serviceOption(HttpServerRequest.HttpServerRequest).pipe(
        Effect.flatMap((request) => Effect.fromResult(Url.fromString(this.publicEndpoint ?? this.endpoint, request.pipe(Option.flatMap(HttpServerRequest.toURL), Option.getOrUndefined)))),
        Effect.mapBoth({ onFailure: (cause) => ({ _tag: 'Unavailable' as const, cause }), onSuccess: (url) => (this.forcePathStyle === false ? Url.setHostname(url, `${this.bucket}.${url.hostname}`) : Url.setPathname(url, joinPath(url, encodeURIComponent(this.bucket)))) }),
    );

    readonly sign: NonNullable<Provider['sign']> = {
        maxExpiry: Duration.days(7),
        run: Effect.fnUntraced({ self: this }, function* (target, { attributes, size, overwrite, signedAt, expiresAt }) {
            const [bucket, { accessKeyId, secretAccessKey, sessionToken }] = yield* Effect.all([this.bucketUrl, Effect.isEffect(this.credentials) ? this.credentials : Effect.succeed(this.credentials)]);
            const [, ...segments] = yield* Effect.try({ try: () => encodeKeyPath(`${this.bucket}/${target.key}`, { keys: 'verbatim' }).split('/'), catch: (cause) => ({ _tag: 'InvalidKey' as const, cause }) });
            const lifetime = signedAt.pipe(DateTime.distance(expiresAt), Duration.toSeconds, Math.floor);
            const attributeHeaders = ObjectInfo.headers(attributes, { attribute: '', metadata: 'x-amz-meta-' });
            const createOnlyHeader = { ...(!overwrite && { 'if-none-match': '*' }) };
            const contentLength = { ...(size !== undefined && { 'content-length': `${size}` }) };
            const {
                query,
                headers = {},
                implied = {},
            }: Partial<Record.ReadonlyRecord<'headers' | 'implied', Record.ReadonlyRecord<string, string>>> & { readonly query?: Record.ReadonlyRecord<string, UrlParams.Coercible> } = PresignedUrl.Request.match(target, {
                GetObject: () => ({ query: ObjectInfo.headers({ ...attributes, metadata: {} }, { attribute: 'response-', metadata: '' }) }),
                DeleteObject: () => ({}),
                PutObject: () => ({ headers: { ...attributeHeaders, ...createOnlyHeader }, implied: contentLength }),
                CreateMultipartUpload: () => ({ query: { uploads: '' }, headers: attributeHeaders }),
                UploadPart: ({ uploadId, partNumber }) => ({ query: { uploadId, partNumber }, implied: contentLength }),
                ListParts: ({ uploadId, partNumberMarker }) => ({ query: { uploadId, 'part-number-marker': partNumberMarker } }),
                CompleteMultipartUpload: ({ uploadId }) => ({ query: { uploadId }, headers: createOnlyHeader }),
                AbortMultipartUpload: ({ uploadId }) => ({ query: { uploadId } }),
            });
            const signer = new AwsV4Signer({
                method: PresignedUrl.methods[target._tag],
                url: pipe(bucket, Url.setPathname(joinPath(bucket, segments.join('/'))), Url.setUrlParams({ ...query, 'X-Amz-Expires': lifetime })).href,
                headers: { ...headers, ...implied },
                accessKeyId: Redacted.value(accessKeyId),
                secretAccessKey: Redacted.value(secretAccessKey),
                ...(sessionToken !== undefined && { sessionToken: Redacted.value(sessionToken) }),
                service: 's3',
                region: this.region,
                cache: this.#signingKeys,
                datetime: DateTime.formatIso(signedAt).replaceAll(/[\-:]|\.\d+/gv, ''),
                signQuery: true,
                allHeaders: true,
            });
            const { url } = yield* Effect.tryPromise({ try: () => signer.sign(), catch: (cause) => ({ _tag: 'Unavailable' as const, cause }) });
            return { url: Url.setSearch(url, url.search.replaceAll('+', '%20')).href, headers };
        }),
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const joinPath = ({ pathname }: URL, path: string) => `${pathname.replace(/\/?$/v, '/')}${path}`.replaceAll(/[!'\(\)*]/gv, (char) => `%${Hex.encode(char).toUpperCase()}`);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SignatureV4 };
