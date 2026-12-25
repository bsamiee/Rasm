import type { RateLimitBindingOptions } from '@cloudflare/config/public';
import { CacheControl } from '@rasm/http/message/cache-control';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { type Array, type ByteSize, Cron, Data, Duration, Record, Result, Schema, String, Struct } from 'effect';
import type { Entity } from 'effect/cluster';
import { Reserved } from '#/app/reserved';
import { HostingError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const APP_NAME = /^[a-z](?:[\-0-9a-z]{0,61}[0-9a-z])?$/v;
const ENV_VARIABLE = /^[A-Z][0-9A-Z]*(?:_[0-9A-Z]+)*$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = Data.TaggedEnum<{
    Sqlite: object;
    Postgres: object;
    Bucket: (typeof App.Bucket)['Type'];
    Kv: object;
    Secret: object;
    Webhook: { readonly path: `/${string}` };
    Text: { readonly value: string };
    Json: { readonly value: Schema.MutableJson };
    Queue: object;
    Workflow: object;
    DurableObject: { readonly entities: Array.NonEmptyReadonlyArray<Entity.Any> };
    Images: object;
    RateLimit: RateLimitBindingOptions['simple'];
}>;

const PositiveDuration = Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true }));
const BucketAges = Schema.Record(Schema.String, PositiveDuration);
const Access = Schema.Struct({ allowedEmails: Schema.NonEmptyArray(Schema.NonEmptyString) });

class App<const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>, const A extends typeof Access.Type | undefined = typeof Access.Type | undefined, const S extends Record.ReadonlyRecord<string, string> = Record.ReadonlyRecord<string, string>> extends Data.Class<{
    readonly name: string;
    readonly env: E;
    readonly access: A;
    readonly schedules: S;
    readonly domains: readonly string[];
    readonly cache: Record.ReadonlyRecord<'document' | 'hashedAsset' | 'publicAsset' | 'api', CacheControl>;
    readonly responses: ResponsePolicy | false;
    readonly limits: { readonly cpus: number; readonly memory: ByteSize.ByteSize } | undefined;
    readonly gracefulShutdownTimeout: Duration.Duration;
}> {
    static readonly Binding = Data.taggedEnum<Binding>();
    static readonly environments = { production: { suffix: '', protect: true }, preview: { suffix: '-preview', protect: false } } as const;
    static readonly Bucket = Schema.Struct({
        abortMultipartUpload: PositiveDuration,
        expire: Schema.optionalKey(Schema.Struct(Record.map(App.environments, () => Schema.optionalKey(BucketAges)))),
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
    static readonly probes = { liveness: '/livez', readiness: '/readyz' } as const;

    static readonly #decodeBucket = Schema.decodeResult(App.Bucket, { errors: 'all' });
    static readonly #decodeAccess = Schema.decodeResult(Schema.UndefinedOr(Access), { errors: 'all' });
    static readonly #reservedVariables: ReadonlySet<string> = new Set(Record.values(Reserved.variables));

    private constructor(props: Pick<App<E, A, S>, 'name' | 'env' | 'access' | 'schedules' | 'domains' | 'cache' | 'responses' | 'limits' | 'gracefulShutdownTimeout'>) {
        super(props);
    }

    static make<const B extends Record.ReadonlyRecord<string, Binding> = Readonly<Record<never, Binding>>, const C extends typeof Access.Type | undefined = undefined, const T extends Record.ReadonlyRecord<string, string> = Readonly<Record<never, string>>>(
        props: Pick<App, 'name'> & { readonly env?: B; readonly access?: C; readonly schedules?: T; readonly domains?: readonly string[]; readonly cache?: Partial<App['cache']>; readonly responses?: App['responses']; readonly limits?: App['limits']; readonly gracefulShutdownTimeout?: Duration.Input },
    ): App<B, C, T>;
    static make({
        name,
        env = {},
        access,
        schedules = {},
        domains = [],
        cache,
        responses = ResponsePolicy.make({}),
        limits,
        gracefulShutdownTimeout = Duration.seconds(20),
    }: Pick<App, 'name'> & Partial<Omit<App, 'cache' | 'gracefulShutdownTimeout'>> & { readonly cache?: Partial<App['cache']>; readonly gracefulShutdownTimeout?: Duration.Input }): App {
        const app = new App({
            name,
            env,
            access,
            responses,
            limits,
            schedules,
            domains,
            gracefulShutdownTimeout: Duration.fromInputUnsafe(gracefulShutdownTimeout),
            cache: {
                document: CacheControl.make({ private: true, 'no-cache': true }),
                hashedAsset: CacheControl.make({ public: true, 'max-age': Duration.days(365), immutable: true }),
                publicAsset: CacheControl.make({ public: true, 'max-age': Duration.zero, 'must-revalidate': true }),
                api: CacheControl.noStore,
                ...cache,
            },
        });
        const fits = (...variables: readonly string[]) => Struct.keys(App.environments).every((environment) => app.resourceName(environment, ...variables).length <= 63);
        return Result.all([
            APP_NAME.test(name) && fits() ? Result.void : Result.fail(HostingError.of({ _tag: 'Invalid' }, 'name')),
            App.#decodeAccess(access).pipe(Result.mapError(HostingError.from({ _tag: 'Invalid' }, 'access'))),
            ...domains.map((domain) => (URL.parse(`https://${domain}`)?.host === domain ? Result.void : Result.fail(HostingError.of({ _tag: 'Invalid' }, `domains.${domain}`)))),
            ...Record.collect(schedules, (schedule, expression) => Cron.parse(expression).pipe(Result.mapError(HostingError.from({ _tag: 'Invalid' }, `schedules.${schedule}`)))),
            ...Record.collect(env, (variable, binding) =>
                Result.all([ENV_VARIABLE.test(variable) && !App.#reservedVariables.has(variable) && fits(variable) ? Result.void : Result.failVoid, App.Binding.$is('Bucket')(binding) ? App.#decodeBucket(binding) : Result.void]).pipe(Result.mapError(HostingError.from({ _tag: 'Invalid' }, `env.${variable}`))),
            ),
        ]).pipe(
            Result.map(() => app),
            Result.getOrThrow,
        );
    }

    storageName(environment: keyof typeof App.environments, variable: string, scope?: string) {
        return scope === undefined ? this.resourceName(environment, variable) : this.resourceName('production', variable, scope);
    }

    resourceName(environment: keyof typeof App.environments, ...variables: readonly string[]) {
        return `${[this.name, ...variables].flatMap((part) => (String.isNonEmpty(part) ? [String.snakeToKebab(String.toLowerCase(part))] : [])).join('-')}${App.environments[environment].suffix}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { App };
