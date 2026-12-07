import * as Confluent from '@confluentinc/schemaregistry';
import { Array, Boolean, Clock, Context, Effect, Layer, Match, Option, Predicate, Record, Redacted, Result, Schema } from 'effect';
import { ContractError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type KmsDriver = (typeof KmsDriver.literals)[number];
type RuleConfigValue = string | Redacted.Redacted<string>;

type KmsDriverConfig =
    | {
          readonly kind: 'aws';
          readonly accessKeyId?: string | undefined;
          readonly secretAccessKey?: Redacted.Redacted<string> | undefined;
          readonly profile?: string | undefined;
          readonly roleArn?: string | undefined;
          readonly roleSessionName?: string | undefined;
          readonly roleExternalId?: string | undefined;
      }
    | {
          readonly kind: 'azure';
          readonly tenantId?: string | undefined;
          readonly clientId?: string | undefined;
          readonly clientSecret?: Redacted.Redacted<string> | undefined;
          readonly saveKeyVersion?: boolean | undefined;
      }
    | {
          readonly kind: 'gcp';
          readonly accountType?: string | undefined;
          readonly clientId?: string | undefined;
          readonly clientEmail?: string | undefined;
          readonly privateKeyId?: string | undefined;
          readonly privateKey?: Redacted.Redacted<string> | undefined;
      }
    | {
          readonly kind: 'hcvault';
          readonly tokenId?: Redacted.Redacted<string> | undefined;
          readonly namespace?: string | undefined;
          readonly approleRoleId?: string | undefined;
          readonly approleSecretId?: Redacted.Redacted<string> | undefined;
      }
    | {
          readonly kind: 'local';
          readonly secret?: Redacted.Redacted<string> | undefined;
      };

interface EncryptionRulesConfig {
    readonly field?: boolean | undefined;
    readonly message?: boolean | undefined;
    readonly kmsDrivers?: readonly (KmsDriver | KmsDriverConfig)[] | undefined;
}

interface RuleExecutorsConfig {
    readonly cel?: boolean | undefined;
    readonly jsonata?: boolean | undefined;
    readonly encryption?: boolean | EncryptionRulesConfig | undefined;
    readonly executors?: readonly Confluent.RuleExecutor[] | undefined;
    readonly actions?: readonly Confluent.RuleAction[] | undefined;
    readonly overrides?: readonly Confluent.RuleOverride[] | undefined;
    readonly ruleConfig?: Record.ReadonlyRecord<string, RuleConfigValue> | undefined;
}

interface RuleExecutorsService {
    readonly executorTypes: readonly string[];
    readonly actionTypes: readonly string[];
    readonly kmsDrivers: readonly KmsDriver[];
    readonly ruleConfig: Record.ReadonlyRecord<string, string>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ruleRegistries = new WeakMap<RuleExecutorsService, Confluent.RuleRegistry>();

// --- [MODELS] --------------------------------------------------------------------------

const KmsDriver = Schema.Literals(['aws', 'gcp', 'azure', 'hcvault', 'local']);

// --- [SERVICES] ------------------------------------------------------------------------

class RuleExecutors extends Context.Service<RuleExecutors, RuleExecutorsService>()('@rasm/event-contracts/rules/RuleExecutors') {
    static readonly KmsDriver = KmsDriver;

    static readonly layer = (config: RuleExecutorsConfig = {}): Layer.Layer<RuleExecutors, ContractError> =>
        Layer.effect(
            RuleExecutors,
            Effect.gen(function* () {
                const clock = yield* Clock.Clock;
                const encryptionClock: Confluent.Clock = { now: () => clock.currentTimeMillisUnsafe() };
                const encryption = Match.value(config.encryption).pipe(
                    Match.when(true, () => ({ field: true, message: false, kmsDrivers: Array.empty<KmsDriver | KmsDriverConfig>() })),
                    Match.whenOr(false, undefined, () => undefined),
                    Match.orElse((resolved) => ({ field: resolved.field ?? true, message: resolved.message ?? false, kmsDrivers: resolved.kmsDrivers ?? [] })),
                );
                const kmsEntries = encryption?.kmsDrivers ?? [];
                const kmsKinds = Array.dedupe(kmsEntries.map((entry) => (Predicate.isString(entry) ? entry : entry.kind)));
                const configEntries = [...kmsEntries.flatMap((entry) => (Predicate.isString(entry) ? [] : Record.toEntries(kmsRuleEntries(entry)))), ...Record.toEntries(config.ruleConfig ?? {})];
                const ruleConfig = Record.fromEntries(Array.filterMap(configEntries, ([key, value]) => (value === undefined ? Result.failVoid : Result.succeed([key, Redacted.isRedacted(value) ? Redacted.value(value) : value] as const))));
                const onConfigError = ContractError.configuration('rules', 'rule executor initialization');
                yield* Effect.forEach(
                    kmsKinds,
                    (kind) =>
                        Effect.try({
                            try: () => {
                                Confluent.getKmsDriver(kmsDriverTable[kind].PREFIX);
                            },
                            catch: () => undefined,
                        }).pipe(
                            Effect.catch(() =>
                                Effect.try({
                                    try: () => {
                                        kmsDriverTable[kind].register();
                                    },
                                    catch: onConfigError,
                                }),
                            ),
                        ),
                    { discard: true },
                );
                const acquired = yield* Effect.acquireRelease(
                    Effect.try({
                        try: () => {
                            const registry = new Confluent.RuleRegistry();
                            const executors: readonly Confluent.RuleExecutor[] = [
                                ...(config.cel === true ? [new Confluent.CelExecutor(), new Confluent.CelFieldExecutor()] : []),
                                ...(config.jsonata === true ? [new Confluent.JsonataExecutor()] : []),
                                ...(encryption?.field === true ? [new Confluent.FieldEncryptionExecutor(encryptionClock)] : []),
                                ...(encryption?.message === true ? [new Confluent.EncryptionExecutor(encryptionClock)] : []),
                                ...(config.executors ?? []),
                            ];
                            executors.forEach((executor) => {
                                registry.registerExecutor(executor);
                            });
                            (config.actions ?? []).forEach((action) => {
                                registry.registerAction(action);
                            });
                            (config.overrides ?? []).forEach((override) => {
                                registry.registerOverride({ ...override });
                            });
                            const service: RuleExecutorsService = {
                                executorTypes: registry.getExecutors().map((executor) => executor.type()),
                                actionTypes: registry.getActions().map((action) => action.type()),
                                kmsDrivers: kmsKinds,
                                ruleConfig,
                            };
                            ruleRegistries.set(service, registry);
                            return { registry, service };
                        },
                        catch: onConfigError,
                    }),
                    ({ registry, service }) =>
                        Effect.forEach([...registry.getExecutors(), ...registry.getActions()], closeRule, { discard: true }).pipe(
                            Effect.andThen(
                                Effect.sync(() => {
                                    ruleRegistries.delete(service);
                                    registry.clear();
                                    Boolean.match(Array.isReadonlyArrayNonEmpty(kmsKinds), {
                                        onFalse: () => undefined,
                                        onTrue: () => {
                                            Confluent.clearKmsClients();
                                        },
                                    });
                                }),
                            ),
                        ),
                );
                return acquired.service;
            }),
        );

    static readonly registryOf = (service: RuleExecutorsService): Option.Option<Confluent.RuleRegistry> => Option.fromUndefinedOr(ruleRegistries.get(service));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const closeRule = (rule: { readonly close: () => unknown; readonly type: () => string }) =>
    Effect.tryPromise({
        try: () => Promise.resolve(rule.close()),
        catch: ContractError.fromForeign(rule.type()),
    }).pipe(Effect.ignore);

const kmsDriverTable = {
    aws: Confluent.AwsKmsDriver,
    gcp: Confluent.GcpKmsDriver,
    azure: Confluent.AzureKmsDriver,
    hcvault: Confluent.HcVaultDriver,
    local: Confluent.LocalKmsDriver,
} as const satisfies Record.ReadonlyRecord<KmsDriver, { readonly PREFIX: string; register(): void }>;

const kmsRuleEntries = Match.type<KmsDriverConfig>().pipe(
    Match.withReturnType<Record.ReadonlyRecord<string, RuleConfigValue | undefined>>(),
    Match.discriminatorsExhaustive('kind')({
        aws: (config) => ({
            [Confluent.AwsKmsDriver.ACCESS_KEY_ID]: config.accessKeyId,
            [Confluent.AwsKmsDriver.SECRET_ACCESS_KEY]: config.secretAccessKey,
            [Confluent.AwsKmsDriver.PROFILE]: config.profile,
            [Confluent.AwsKmsDriver.ROLE_ARN]: config.roleArn,
            [Confluent.AwsKmsDriver.ROLE_SESSION_NAME]: config.roleSessionName,
            [Confluent.AwsKmsDriver.ROLE_EXTERNAL_ID]: config.roleExternalId,
        }),
        azure: (config) => ({
            [Confluent.AzureKmsDriver.TENANT_ID]: config.tenantId,
            [Confluent.AzureKmsDriver.CLIENT_ID]: config.clientId,
            [Confluent.AzureKmsDriver.CLIENT_SECRET]: config.clientSecret,
            [Confluent.AzureKmsDriver.ENCRYPT_AZURE_KEY_VERSION_SAVE]: config.saveKeyVersion?.toString(),
        }),
        gcp: (config) => ({
            [Confluent.GcpKmsDriver.ACCOUNT_TYPE]: config.accountType,
            [Confluent.GcpKmsDriver.CLIENT_ID]: config.clientId,
            [Confluent.GcpKmsDriver.CLIENT_EMAIL]: config.clientEmail,
            [Confluent.GcpKmsDriver.PRIVATE_KEY_ID]: config.privateKeyId,
            [Confluent.GcpKmsDriver.PRIVATE_KEY]: config.privateKey,
        }),
        hcvault: (config) => ({
            [Confluent.HcVaultDriver.TOKEN_ID]: config.tokenId,
            [Confluent.HcVaultDriver.NAMESPACE]: config.namespace,
            [Confluent.HcVaultDriver.APPROLE_ROLE_ID]: config.approleRoleId,
            [Confluent.HcVaultDriver.APPROLE_SECRET_ID]: config.approleSecretId,
        }),
        local: (config) => ({
            [Confluent.LocalKmsDriver.SECRET]: config.secret,
        }),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { RuleExecutors };
