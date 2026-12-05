import { Data, Duration, flow, Record, Result, Schema, String, Struct } from 'effect';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = Data.TaggedEnum<{
    Sqlite: object;
    Postgres: object;
    Bucket: typeof Bucket.Type;
    Kv: object;
    Secret: object;
    Text: { readonly value: string };
    Json: { readonly value: Schema.MutableJson };
}>;
type Environment = keyof typeof ENVIRONMENTS;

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
const CorsMaxAge = Schema.Duration.check(
    Schema.makeFilter((duration) => Duration.isFinite(duration) && Duration.between(duration, { minimum: Duration.zero, maximum: Duration.days(1) }), {
        expected: 'a finite duration between 0 and 1 day',
    }),
);
const Bucket = Schema.Struct({
    abortMultipartUpload: PositiveDuration,
    expire: Schema.optionalKey(Schema.Struct(Record.map(ENVIRONMENTS, () => Schema.optionalKey(Schema.Record(Schema.String, PositiveDuration))))),
    infrequentAccess: Schema.optionalKey(Schema.Record(Schema.String, PositiveDuration)),
    cors: Schema.Struct({
        origins: Schema.NonEmptyArray(Schema.NonEmptyString),
        methods: Schema.NonEmptyArray(Schema.Literals(['GET', 'PUT', 'POST', 'DELETE', 'HEAD'])),
        headers: Schema.Array(Schema.NonEmptyString),
        exposeHeaders: Schema.Array(Schema.NonEmptyString),
        maxAge: CorsMaxAge,
    }).pipe(Schema.Array, Schema.optionalKey),
});
const AllowedEmails = Schema.Array(Schema.NonEmptyString);
const decodeBucket = Schema.decodeResult(Bucket, { errors: 'all' });
const decodeAllowedEmails = Schema.decodeResult(AllowedEmails, { errors: 'all' });

class WebApp<const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>> extends Data.Class<{
    readonly name: string;
    readonly env: E;
    readonly access: { readonly allowedEmails: readonly string[] };
}> {
    // --- [DESCRIPTORS]

    static readonly Binding = Data.taggedEnum<Binding>();
    static readonly environments = ENVIRONMENTS;
    static readonly bundle = { environment: 'node', entry: 'index' } as const;
    static readonly probes = { liveness: '/livez', readiness: '/readyz' } as const;
    static readonly environmentVariable = 'APP_ENVIRONMENT' as const;

    // --- [CONSTRUCTORS]

    private constructor(props: { readonly name: string; readonly env: E; readonly access: { readonly allowedEmails: readonly string[] } }) {
        super(props);
    }

    static readonly make = <const B extends Record.ReadonlyRecord<string, Binding>>({ name, env, access = { allowedEmails: [] } }: { readonly name: string; readonly env: B; readonly access?: { readonly allowedEmails: readonly string[] } }): WebApp<B> => {
        if (!APP_NAME.test(name)) {
            throw HostingError.of({ _tag: 'InvalidConfiguration' }, 'name')();
        }
        const emails = decodeAllowedEmails(access.allowedEmails);
        if (Result.isFailure(emails)) {
            throw HostingError.of({ _tag: 'InvalidConfiguration' }, 'access.allowedEmails')(emails.failure);
        }
        const app = new WebApp({ name, env, access });
        for (const [variable, binding] of Record.toEntries(env)) {
            if (!ENV_VARIABLE.test(variable) || variable === WebApp.environmentVariable) {
                throw HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${variable}`)();
            }
            for (const environment of Struct.keys(ENVIRONMENTS)) {
                if (app.resourceName(environment, variable).length > 63) {
                    throw HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${variable}`)();
                }
            }
            if (WebApp.Binding.$is('Bucket')(binding)) {
                const decoded = decodeBucket(binding);
                if (Result.isFailure(decoded)) {
                    throw HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${variable}`)(decoded.failure);
                }
            }
        }
        return app;
    };

    // --- [NAMING]

    resourceName(environment: Environment, ...variables: readonly string[]) {
        return `${[this.name, ...variables].filter(String.isNonEmpty).map(flow(String.toLowerCase, String.snakeToKebab)).join('-')}${ENVIRONMENTS[environment].suffix}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebApp };
