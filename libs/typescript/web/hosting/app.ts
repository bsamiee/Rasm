import { CacheControl } from '@rasm/http/message/cache-control';
import { ResponsePolicy } from '@rasm/http/policy/response';
import type { RateLimitBindingOptions } from 'cf/config';
import { type Array, Data, Duration, flow, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import type { Entity } from 'effect/cluster';
import { HostingError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = Data.TaggedEnum<{
    Sqlite: object;
    Postgres: object;
    Bucket: (typeof WebApp.Bucket)['Type'];
    Kv: object;
    Secret: object;
    Text: { readonly value: string };
    Json: { readonly value: Schema.MutableJson };
    Queue: object;
    Workflow: object;
    DurableObject: { readonly entities: Array.NonEmptyReadonlyArray<Entity.Any> };
    Images: object;
    RateLimit: RateLimitBindingOptions['simple'];
}>;
type Declared = { readonly cache?: Partial<WebApp['cache']>; readonly responses?: WebApp['responses'] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const APP_NAME = /^[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/u;
const ENV_VARIABLE = /^[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*$/u;

// --- [MODELS] --------------------------------------------------------------------------

const PositiveDuration = Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true }));
const BucketAges = Schema.Record(Schema.String, PositiveDuration);
class Access extends Schema.Opaque<Access>()(Schema.Struct({ allowedEmails: Schema.NonEmptyArray(Schema.NonEmptyString) })) {}

class WebApp<const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>, const A extends Access | undefined = Access | undefined> extends Data.Class<{
    readonly name: string;
    readonly env: E;
    readonly access: A;
    readonly cache: Record.ReadonlyRecord<'document' | 'hashedAsset' | 'publicAsset' | 'api', CacheControl>;
    readonly responses: ResponsePolicy | false;
}> {
    // --- [DESCRIPTORS]

    static readonly Binding = Data.taggedEnum<Binding>();
    static readonly clustered = Predicate.or(WebApp.Binding.$is('Queue'), Predicate.or(WebApp.Binding.$is('Workflow'), WebApp.Binding.$is('DurableObject')));
    static readonly environments = {
        production: { suffix: '', protect: true },
        preview: { suffix: '-preview', protect: false },
    } as const;
    static readonly Bucket = Schema.Struct({
        abortMultipartUpload: PositiveDuration,
        expire: Schema.optionalKey(Schema.Struct(Record.map(WebApp.environments, () => Schema.optionalKey(BucketAges)))),
        infrequentAccess: Schema.optionalKey(BucketAges),
        cors: Schema.Struct({
            origins: Schema.NonEmptyArray(Schema.NonEmptyString),
            methods: Schema.NonEmptyArray(Schema.Literals(['GET', 'PUT', 'POST', 'DELETE', 'HEAD'])),
            headers: Schema.Array(Schema.NonEmptyString),
            exposeHeaders: Schema.Array(Schema.NonEmptyString),
            maxAge: Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.days(1) })),
        }).pipe(Schema.Array, Schema.optionalKey),
    });
    static readonly bundle = { environment: 'node', entry: 'index', assets: 'assets', chunks: 'chunks' } as const;
    static readonly workerAssets = { binding: 'ASSETS', variable: 'APP_ASSETS_BINDING', headers: '_headers' } as const;
    static readonly clusterObjects = { entityNamespace: 'ClusterEntity', workflowNamespace: 'ClusterWorkflow', queueNamespace: 'ClusterDurableQueue', singletonNamespace: 'ClusterSingleton' } as const;
    static readonly probes = { liveness: '/livez', readiness: '/readyz' } as const;
    static readonly environmentVariable = 'APP_ENVIRONMENT' as const;

    // --- [CONSTRUCTORS]

    static readonly #decodeBucket = Schema.decodeResult(WebApp.Bucket, { errors: 'all' });
    static readonly #decodeAccess = Schema.decodeResult(Schema.UndefinedOr(Access), { errors: 'all' });
    static readonly #reservedVariables: ReadonlySet<string> = new Set([WebApp.environmentVariable, WebApp.workerAssets.variable]);

    private constructor(props: Pick<WebApp<E, A>, 'name' | 'env' | 'access' | 'cache' | 'responses'>) {
        super(props);
    }

    static make<const B extends Record.ReadonlyRecord<string, Binding>>(props: Pick<WebApp<B>, 'name' | 'env'> & Declared): WebApp<B, undefined>;
    static make<const B extends Record.ReadonlyRecord<string, Binding>, const C extends Access>(props: Pick<WebApp<B, C>, 'name' | 'env' | 'access'> & Declared): WebApp<B, C>;
    static make<const B extends Record.ReadonlyRecord<string, Binding>>({ name, env, access, cache, responses = ResponsePolicy.make({}) }: Pick<WebApp<B>, 'name' | 'env'> & Declared & { readonly access?: Access }): WebApp<B> {
        const app = new WebApp({
            name,
            env,
            access,
            responses,
            cache: { document: { private: true, 'no-cache': true }, hashedAsset: { public: true, 'max-age': Duration.days(365), immutable: true }, publicAsset: { public: true, 'max-age': Duration.zero, 'must-revalidate': true }, api: CacheControl.noStore, ...cache },
        });
        const fits = (...variables: readonly string[]) => Struct.keys(WebApp.environments).every((environment) => app.resourceName(environment, ...variables).length <= 63);
        return Result.all([
            APP_NAME.test(name) && fits() ? Result.void : Result.fail(HostingError.of({ _tag: 'Invalid' }, 'name')()),
            WebApp.#decodeAccess(access).pipe(Result.mapError(HostingError.of({ _tag: 'Invalid' }, 'access'))),
            ...Record.collect(app.cache, (routeClass, policy) => Schema.encodeResult(CacheControl)(policy).pipe(Result.mapError(HostingError.of({ _tag: 'Invalid' }, `cache.${routeClass}`)))),
            ...Record.collect(env, (variable, binding) =>
                Result.all([ENV_VARIABLE.test(variable) && !WebApp.#reservedVariables.has(variable) && fits(variable) ? Result.void : Result.failVoid, WebApp.Binding.$is('Bucket')(binding) ? WebApp.#decodeBucket(binding) : Result.void]).pipe(Result.mapError(HostingError.of({ _tag: 'Invalid' }, `env.${variable}`))),
            ),
        ]).pipe(
            Result.map(() => app),
            Result.getOrThrow,
        );
    }

    // --- [NAMING]

    resourceName(environment: keyof typeof WebApp.environments, ...variables: readonly string[]) {
        return `${[this.name, ...variables].filter(String.isNonEmpty).map(flow(String.toLowerCase, String.snakeToKebab)).join('-')}${WebApp.environments[environment].suffix}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebApp };
