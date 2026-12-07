import { Data, Duration, flow, Record, Result, Schema, String, Struct } from 'effect';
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
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const APP_NAME = /^[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/u;
const ENV_VARIABLE = /^[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*$/u;

// --- [MODELS] --------------------------------------------------------------------------

const PositiveDuration = Schema.Duration.check(
    Schema.makeFilter((duration) => Duration.isFinite(duration) && Duration.isPositive(duration), {
        expected: 'a finite positive duration',
    }),
);
const BucketAges = Schema.Record(Schema.String, PositiveDuration);

class WebApp<const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>> extends Data.Class<{
    readonly name: string;
    readonly env: E;
    readonly access: { readonly allowedEmails: readonly string[] };
}> {
    // --- [DESCRIPTORS]

    static readonly Binding = Data.taggedEnum<Binding>();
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
            maxAge: Schema.Duration.check(
                Schema.makeFilter((duration) => Duration.between(duration, { minimum: Duration.zero, maximum: Duration.days(1) }), {
                    expected: 'a finite duration between 0 and 1 day',
                }),
            ),
        }).pipe(Schema.Array, Schema.optionalKey),
    });
    static readonly bundle = { environment: 'node', entry: 'index', assets: 'assets', chunks: 'chunks' } as const;
    static readonly workerAssets = { binding: 'ASSETS', variable: 'APP_ASSETS_BINDING' } as const;
    static readonly probes = { liveness: '/livez', readiness: '/readyz' } as const;
    static readonly environmentVariable = 'APP_ENVIRONMENT' as const;

    // --- [CONSTRUCTORS]

    static readonly #decodeBucket = Schema.decodeResult(WebApp.Bucket, { errors: 'all' });
    static readonly #decodeAllowedEmails = Schema.decodeResult(Schema.Array(Schema.NonEmptyString), { errors: 'all' });
    static readonly #reservedVariables: ReadonlySet<string> = new Set([WebApp.environmentVariable, WebApp.workerAssets.variable]);

    private constructor(props: Pick<WebApp<E>, 'name' | 'env' | 'access'>) {
        super(props);
    }

    static readonly make = <const B extends Record.ReadonlyRecord<string, Binding>>({ name, env, access = { allowedEmails: [] } }: Pick<WebApp<B>, 'name' | 'env'> & Partial<Pick<WebApp<B>, 'access'>>): WebApp<B> => {
        const app = new WebApp({ name, env, access });
        const fits = (...variables: readonly string[]) => Struct.keys(WebApp.environments).every((environment) => app.resourceName(environment, ...variables).length <= 63);
        return Result.all([
            APP_NAME.test(name) && fits() ? Result.void : Result.fail(HostingError.of({ _tag: 'Invalid' }, 'name')()),
            WebApp.#decodeAllowedEmails(access.allowedEmails).pipe(Result.mapError(HostingError.of({ _tag: 'Invalid' }, 'access.allowedEmails'))),
            ...Record.collect(env, (variable, binding) =>
                Result.all([ENV_VARIABLE.test(variable) && !WebApp.#reservedVariables.has(variable) && fits(variable) ? Result.void : Result.failVoid, WebApp.Binding.$is('Bucket')(binding) ? WebApp.#decodeBucket(binding) : Result.void]).pipe(Result.mapError(HostingError.of({ _tag: 'Invalid' }, `env.${variable}`))),
            ),
        ]).pipe(
            Result.map(() => app),
            Result.getOrThrow,
        );
    };

    // --- [NAMING]

    resourceName(environment: keyof typeof WebApp.environments, ...variables: readonly string[]) {
        return `${[this.name, ...variables].filter(String.isNonEmpty).map(flow(String.toLowerCase, String.snakeToKebab)).join('-')}${WebApp.environments[environment].suffix}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebApp };
