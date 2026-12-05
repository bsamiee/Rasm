import { Array, Data, Duration, Effect, flow, Record, Schema, String } from 'effect';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface BucketOptions {
    readonly abortMultipartUpload: Duration.Duration;
    readonly expire?: Readonly<Partial<Record<Environment, Record.ReadonlyRecord<string, Duration.Duration>>>>;
    readonly infrequentAccess?: Record.ReadonlyRecord<string, Duration.Duration>;
    readonly cors?: readonly {
        readonly origins: readonly string[];
        readonly methods: readonly ('GET' | 'PUT' | 'POST' | 'DELETE' | 'HEAD')[];
        readonly headers: readonly string[];
        readonly exposeHeaders: readonly string[];
        readonly maxAge: Duration.Duration;
    }[];
}
type Binding = Data.TaggedEnum<{
    Sqlite: object;
    Postgres: object;
    Bucket: BucketOptions;
    Kv: object;
    Secret: object;
    Text: { readonly value: string };
    Json: { readonly value: Schema.MutableJson };
}>;
type Environment = keyof typeof ENVIRONMENTS;

// --- [CONSTANTS] -----------------------------------------------------------------------

const APP_NAME = /^[a-z][a-z0-9-]{0,62}$/u;
const ENV_VARIABLE = /^[A-Z][A-Z0-9_]*$/u;
const MAX_CORS_AGE = Duration.days(1);
const ENVIRONMENTS = {
    production: { suffix: '', protect: true },
    preview: { suffix: '-preview', protect: false },
} as const;
const BUNDLE = { environment: 'node', entry: 'index' } as const;
const PROBES = { liveness: '/livez', readiness: '/readyz' } as const;
const ENVIRONMENT_VARIABLE = 'APP_ENVIRONMENT' as const;

// --- [MODELS] --------------------------------------------------------------------------

class WebApp<const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>> extends Data.Class<{
    readonly name: string;
    readonly env: E;
    readonly access: { readonly allowedEmails: readonly string[] };
}> {
    static readonly Binding = Data.taggedEnum<Binding>();
    static readonly environments = ENVIRONMENTS;
    static readonly bundle = BUNDLE;
    static readonly probes = PROBES;
    static readonly environmentVariable = ENVIRONMENT_VARIABLE;
    static readonly maxCorsAge = MAX_CORS_AGE;

    static readonly make = <const B extends Record.ReadonlyRecord<string, Binding>>({ name, env, access = { allowedEmails: [] } }: { readonly name: string; readonly env: B; readonly access?: { readonly allowedEmails: readonly string[] } }): WebApp<B> => {
        if (!APP_NAME.test(name)) {
            throw HostingError.of({ _tag: 'InvalidConfiguration' }, `WebApp name "${name}" must match ${APP_NAME.source}`)();
        }
        for (const [variable, binding] of Record.toEntries(env)) {
            if (!ENV_VARIABLE.test(variable)) {
                throw HostingError.of({ _tag: 'InvalidConfiguration' }, `WebApp binding "${variable}" must match ${ENV_VARIABLE.source}`)();
            }
            if (WebApp.Binding.$is('Bucket')(binding)) {
                assertBucketValid(variable, binding);
            }
        }
        return new WebApp({ name, env, access });
    };

    static readonly validateBucket = (subject: string, bucket: BucketOptions): Effect.Effect<void, HostingError> =>
        Effect.try({
            try: () => assertBucketValid(subject, bucket),
            catch: (cause) => (Schema.is(HostingError)(cause) ? cause : HostingError.of({ _tag: 'InvalidConfiguration' }, subject)(cause)),
        });

    resourceName(environment: Environment, ...variables: readonly string[]) {
        return `${Array.filter([this.name, ...variables], String.isNonEmpty)
            .map(flow(String.toLowerCase, String.snakeToKebab))
            .join('-')}${ENVIRONMENTS[environment].suffix}`;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const assertPositiveDuration = (subject: string, duration: Duration.Duration) => {
    if (!Duration.isFinite(duration) || !Duration.isPositive(duration)) {
        throw HostingError.of({ _tag: 'InvalidConfiguration' }, `${subject} must be a finite positive duration`)();
    }
};
const assertBucketValid = (subject: string, { abortMultipartUpload, expire = {}, infrequentAccess = {}, cors = [] }: BucketOptions) => {
    assertPositiveDuration(`${subject}.abortMultipartUpload`, abortMultipartUpload);
    for (const [environment, rules] of Object.entries(expire)) {
        for (const [prefix, duration] of Record.toEntries(rules)) {
            assertPositiveDuration(`${subject}.expire.${environment}["${prefix}"]`, duration);
        }
    }
    for (const [prefix, duration] of Record.toEntries(infrequentAccess)) {
        assertPositiveDuration(`${subject}.infrequentAccess["${prefix}"]`, duration);
    }
    for (const { maxAge } of cors) {
        if (!Duration.isFinite(maxAge) || Duration.isNegative(maxAge) || !Duration.isLessThanOrEqualTo(maxAge, MAX_CORS_AGE)) {
            throw HostingError.of({ _tag: 'InvalidConfiguration' }, `${subject}.cors.maxAge must be between 0 and ${Duration.toSeconds(MAX_CORS_AGE)} seconds`)();
        }
    }
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebApp };
