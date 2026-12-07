import { Data, Duration, flow, Record, Result, Schema, String, Struct } from 'effect';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = Data.TaggedEnum<{
    Sqlite: object;
    Postgres: object;
    Bucket: Bucket;
    Kv: object;
    Secret: object;
    Text: { readonly value: string };
    Json: { readonly value: Schema.MutableJson };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const APP_NAME = /^[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/u;
const ENV_VARIABLE = /^[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*$/u;
const ENVIRONMENTS = {
    production: { suffix: '', protect: true },
    preview: { suffix: '-preview', protect: false },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const PositiveDuration = Schema.Duration.check(
    Schema.makeFilter((duration) => Duration.isFinite(duration) && Duration.isPositive(duration), {
        expected: 'a finite positive duration',
    }),
);
const BucketAges = Schema.Record(Schema.String, PositiveDuration);
class Bucket extends Schema.Opaque<Bucket>()(
    Schema.Struct({
        abortMultipartUpload: PositiveDuration,
        expire: Schema.optionalKey(Schema.Struct(Record.map(ENVIRONMENTS, () => Schema.optionalKey(BucketAges)))),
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
    }),
) {}

class WebApp<const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>> extends Data.Class<{
    readonly name: string;
    readonly env: E;
    readonly access: { readonly allowedEmails: readonly string[] };
}> {
    // --- [DESCRIPTORS]

    static readonly Binding = Data.taggedEnum<Binding>();
    static readonly environments = ENVIRONMENTS;
    static readonly bundle = { environment: 'node', entry: 'index', assets: 'assets', chunks: 'chunks' } as const;
    static readonly workerAssets = { binding: 'ASSETS', variable: 'APP_ASSETS_BINDING' } as const;
    static readonly probes = { liveness: '/livez', readiness: '/readyz' } as const;
    static readonly environmentVariable = 'APP_ENVIRONMENT' as const;

    // --- [CONSTRUCTORS]

    static readonly #decodeBucket = Schema.decodeResult(Bucket, { errors: 'all' });
    static readonly #decodeAllowedEmails = Schema.decodeResult(Schema.Array(Schema.NonEmptyString), { errors: 'all' });
    static readonly #reservedVariables: ReadonlySet<string> = new Set([WebApp.environmentVariable, WebApp.workerAssets.variable]);

    private constructor(props: { readonly name: string; readonly env: E; readonly access: { readonly allowedEmails: readonly string[] } }) {
        super(props);
    }

    static readonly make = <const B extends Record.ReadonlyRecord<string, Binding>>({ name, env, access = { allowedEmails: [] } }: { readonly name: string; readonly env: B; readonly access?: { readonly allowedEmails: readonly string[] } }): WebApp<B> => {
        const app = new WebApp({ name, env, access });
        const environments = Struct.keys(ENVIRONMENTS);
        const validAppName = APP_NAME.test(name) && environments.every((environment) => app.resourceName(environment).length <= 63);
        return Result.all([
            validAppName ? Result.void : Result.fail(HostingError.of({ _tag: 'InvalidConfiguration' }, 'name')()),
            WebApp.#decodeAllowedEmails(access.allowedEmails).pipe(Result.mapError(HostingError.of({ _tag: 'InvalidConfiguration' }, 'access.allowedEmails'))),
            ...Record.collect(env, (variable, binding) => {
                const invalid = HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${variable}`);
                if (!ENV_VARIABLE.test(variable) || WebApp.#reservedVariables.has(variable) || environments.some((environment) => app.resourceName(environment, variable).length > 63)) {
                    return Result.fail(invalid());
                }
                return WebApp.Binding.$is('Bucket')(binding) ? WebApp.#decodeBucket(binding).pipe(Result.mapError(invalid)) : Result.void;
            }),
        ]).pipe(
            Result.map(() => app),
            Result.getOrThrow,
        );
    };

    // --- [NAMING]

    resourceName(environment: keyof typeof ENVIRONMENTS, ...variables: readonly string[]) {
        return `${[this.name, ...variables].filter(String.isNonEmpty).map(flow(String.toLowerCase, String.snakeToKebab)).join('-')}${ENVIRONMENTS[environment].suffix}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebApp };
