import type { RateLimitBindingOptions } from '@cloudflare/config/public';
import { CacheControl } from '@rasm/http/message/cache-control';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Array, type ByteSize, Cron, Data, Duration, Number, Option, Record, Result, Schema, String, Struct } from 'effect';
import type { Entity } from 'effect/cluster';
import { HostingError } from '#/errors';
import { ReservedNames } from '#/reserved-names';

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

type Options<E = App['env'], A = App['access'], S = Record.ReadonlyRecord<string, string>> = Pick<App, 'name'> &
    Partial<Pick<App, 'domains' | 'responses' | 'limits'>> & { readonly env?: E; readonly access?: A; readonly schedules?: S; readonly cache?: Partial<App['cache']>; readonly gracefulShutdownTimeout?: Duration.Input };

const Access = Schema.Struct({ allowedEmails: Schema.NonEmptyArray(Schema.NonEmptyString) });
const PositiveDuration = Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true }));
const BucketAges = Schema.Record(Schema.String, PositiveDuration);

class App<const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>, const A extends typeof Access.Type | undefined = typeof Access.Type | undefined, const S extends Record.ReadonlyRecord<string, Cron.Cron> = Record.ReadonlyRecord<string, Cron.Cron>> extends Data.Class<{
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

    static readonly bundle = { environment: 'node', entry: 'index', assets: 'assets', chunks: 'chunks' } as const;
    static readonly environments = { production: { suffix: '', protect: true }, preview: { suffix: '-preview', protect: false } } as const;
    static readonly probes = { liveness: '/livez', readiness: '/readyz' } as const;

    static readonly Bucket = Schema.Struct({
        abortMultipartUpload: PositiveDuration,
        expire: Schema.optionalKey(Schema.Struct(Record.map(App.environments, () => Schema.optionalKey(BucketAges)))),
        infrequentAccess: Schema.optionalKey(BucketAges),
        lock: Schema.optionalKey(Schema.Record(Schema.String, Schema.Duration.check(Schema.makeIsGreaterThan({ order: Duration.Order })(Duration.zero)))),
        notify: Schema.optionalKey(
            Schema.Record(
                Schema.NonEmptyString,
                Schema.NonEmptyArray(
                    Schema.Struct({ actions: Schema.NonEmptyArray(Schema.Literals(['PutObject', 'CopyObject', 'CompleteMultipartUpload', 'DeleteObject', 'LifecycleDeletion'])), prefix: Schema.optionalKey(Schema.String), suffix: Schema.optionalKey(Schema.String), description: Schema.optionalKey(Schema.String) }),
                ),
            ),
        ),
        cors: Schema.Struct({
            origins: Schema.NonEmptyArray(Schema.NonEmptyString),
            methods: Schema.NonEmptyArray(Schema.Literals(['GET', 'PUT', 'POST', 'DELETE', 'HEAD'])),
            headers: Schema.Array(Schema.NonEmptyString),
            exposeHeaders: Schema.Array(Schema.NonEmptyString),
            maxAge: Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.days(1) })),
        }).pipe(Schema.Array, Schema.optionalKey),
    });

    static readonly #reservedVariables: ReadonlySet<string> = new Set(Record.values(ReservedNames.variables));

    static readonly #decodeAccess = Schema.decodeResult(Schema.UndefinedOr(Access), { errors: 'all' });
    static readonly #decodeBucket = Schema.decodeResult(App.Bucket, { errors: 'all' });

    private constructor(props: Pick<App<E, A, S>, 'name' | 'env' | 'access' | 'schedules' | 'domains' | 'cache' | 'responses' | 'limits' | 'gracefulShutdownTimeout'>) {
        super(props);
    }

    static make<const B extends App['env'] = Readonly<Record<never, Binding>>, const C extends App['access'] = undefined, const T extends Record.ReadonlyRecord<string, string> = Readonly<Record<never, string>>>(props: Options<B, C, T>): App<B, C, { readonly [K in keyof T]: Cron.Cron }>;
    static make({ name, env = {}, access, schedules = {}, domains = [], cache, responses = ResponsePolicy.make({}), limits, gracefulShutdownTimeout = Duration.seconds(20) }: Options): App {
        return Result.gen(function* () {
            const app = new App({
                name,
                env,
                access,
                responses,
                limits,
                domains,
                schedules: yield* Result.all(Record.map(schedules, (expression, schedule) => Cron.parse(expression, 'UTC').pipe(Result.mapError(HostingError.from({ _tag: 'Invalid' }, `schedules.${schedule}`))))),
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
            yield* APP_NAME.test(name) && fits() ? Result.void : Result.fail(HostingError.of({ _tag: 'Invalid' }, 'name'));
            yield* App.#decodeAccess(access).pipe(Result.mapError(HostingError.from({ _tag: 'Invalid' }, 'access')));
            yield* Result.all(domains.map((domain) => (URL.parse(`https://${domain}`)?.host === domain ? Result.void : Result.fail(HostingError.of({ _tag: 'Invalid' }, `domains.${domain}`)))));
            yield* Result.all(
                Record.map(env, (binding, variable) =>
                    Result.andThen(ENV_VARIABLE.test(variable) && !App.#reservedVariables.has(variable) && fits(variable) ? Result.void : Result.failVoid, App.Binding.$is('Bucket')(binding) ? App.#decodeBucket(binding) : Result.void).pipe(Result.mapError(HostingError.from({ _tag: 'Invalid' }, `env.${variable}`))),
                ),
            );
            return app;
        }).pipe(Result.getOrThrow);
    }

    get cronTriggers(): Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>> {
        return Record.map(
            Array.groupBy(Record.toEntries(this.schedules), ([, schedule]) => {
                const [, minutes, hours, days, months] = String.split(Cron.format(schedule, { includeSeconds: true }), ' ');
                return [minutes, hours, days, months, schedule.weekdays.size === 0 ? '*' : Array.fromIterable(schedule.weekdays).map(Number.increment).join()].join(' ');
            }),
            Array.map(([name]) => name),
        );
    }

    get webhookUrls() {
        return Record.map(Record.filter(this.env, App.Binding.$is('Webhook')), ({ path }) => Option.map(Array.head(this.domains), (domain) => new URL(path, `https://${domain}`)));
    }

    bucketName(environment: keyof typeof App.environments, variable: string, scope?: string) {
        return scope === undefined ? this.resourceName(environment, variable) : this.resourceName('production', variable, scope);
    }

    resourceName(environment: keyof typeof App.environments, ...variables: readonly string[]) {
        return `${[this.name, ...variables].flatMap((part) => (String.isNonEmpty(part) ? [String.snakeToKebab(String.toLowerCase(part))] : [])).join('-')}${App.environments[environment].suffix}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { App };
