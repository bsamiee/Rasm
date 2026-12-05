import {
    AwsKmsDriver,
    AzureKmsDriver,
    CelExecutor,
    CelFieldExecutor,
    clearKmsClients,
    type Clock as ConfluentClock,
    EncryptionExecutor,
    FieldEncryptionExecutor,
    GcpKmsDriver,
    getKmsDriver,
    HcVaultDriver,
    JsonataExecutor,
    LocalKmsDriver,
    type RuleAction,
    type RuleExecutor,
    type RuleOverride,
    RuleRegistry,
} from '@confluentinc/schemaregistry';
import { Array, Clock, Context, Effect, Layer, Match, Option, Record, Redacted, Result, Schema } from 'effect';
import { ContractError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type KmsDriver = typeof KmsDriver.Type;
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
    readonly executors?: readonly RuleExecutor[] | undefined;
    readonly actions?: readonly RuleAction[] | undefined;
    readonly overrides?: readonly Readonly<RuleOverride>[] | undefined;
    readonly ruleConfig?: Readonly<Record<string, RuleConfigValue>> | undefined;
}

interface RuleExecutorsService {
    readonly executorTypes: readonly string[];
    readonly actionTypes: readonly string[];
    readonly kmsDrivers: readonly KmsDriver[];
    readonly ruleConfig: Readonly<Record<string, string>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ruleRegistries = new WeakMap<RuleExecutorsService, RuleRegistry>();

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
                const encryptionClock: ConfluentClock = { now: () => clock.currentTimeMillisUnsafe() };
                const encryption = Match.value(config.encryption).pipe(
                    Match.when(true, () => ({ field: true, message: false, kmsDrivers: Array.empty<KmsDriver | KmsDriverConfig>() })),
                    Match.whenOr(false, undefined, () => undefined),
                    Match.orElse((resolved) => ({ field: resolved.field ?? true, message: resolved.message ?? false, kmsDrivers: resolved.kmsDrivers ?? [] })),
                );
                const kmsEntries = encryption?.kmsDrivers ?? [];
                const kmsKinds = Array.dedupe(kmsEntries.map((entry) => (typeof entry === 'string' ? entry : entry.kind)));
                const configEntries = [...kmsEntries.flatMap((entry) => (typeof entry === 'string' ? [] : Record.toEntries(kmsRuleEntries(entry)))), ...Record.toEntries(config.ruleConfig ?? {})];
                const ruleConfig = Record.fromEntries(
                    Array.filterMap(configEntries, ([key, value]) => {
                        if (value === undefined) {
                            return Result.failVoid;
                        }
                        return Result.succeed([key, Redacted.isRedacted(value) ? Redacted.value(value) : value] as const);
                    }),
                );
                const onConfigError = ContractError.configuration('rules', 'rule executor initialization');
                yield* Effect.forEach(
                    kmsKinds,
                    (kind) =>
                        Effect.try({
                            try: () => {
                                getKmsDriver(kmsDriverTable[kind].PREFIX);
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
                            const registry = new RuleRegistry();
                            const executors: readonly RuleExecutor[] = [
                                ...(config.cel === true ? [new CelExecutor(), new CelFieldExecutor()] : []),
                                ...(config.jsonata === true ? [new JsonataExecutor()] : []),
                                ...(encryption?.field === true ? [new FieldEncryptionExecutor(encryptionClock)] : []),
                                ...(encryption?.message === true ? [new EncryptionExecutor(encryptionClock)] : []),
                                ...(config.executors ?? []),
                            ];
                            for (const executor of executors) {
                                registry.registerExecutor(executor);
                            }
                            for (const action of config.actions ?? []) {
                                registry.registerAction(action);
                            }
                            for (const override of config.overrides ?? []) {
                                registry.registerOverride({ ...override });
                            }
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
                                    if (kmsKinds.length > 0) {
                                        clearKmsClients();
                                    }
                                }),
                            ),
                        ),
                );
                return acquired.service;
            }),
        );

    static readonly registryOf = (service: RuleExecutorsService): Option.Option<RuleRegistry> => Option.fromUndefinedOr(ruleRegistries.get(service));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const closeRule = (rule: { readonly close: () => unknown; readonly type: () => string }) =>
    Effect.tryPromise({
        try: () => Promise.resolve(rule.close()),
        catch: ContractError.fromForeign(rule.type()),
    }).pipe(Effect.ignore);

const kmsDriverTable = {
    aws: AwsKmsDriver,
    gcp: GcpKmsDriver,
    azure: AzureKmsDriver,
    hcvault: HcVaultDriver,
    local: LocalKmsDriver,
} as const satisfies Record<KmsDriver, { readonly PREFIX: string; register(): void }>;

const kmsRuleEntries = Match.type<KmsDriverConfig>().pipe(
    Match.withReturnType<Readonly<Record<string, RuleConfigValue | undefined>>>(),
    Match.discriminatorsExhaustive('kind')({
        aws: (config) => ({
            [AwsKmsDriver.ACCESS_KEY_ID]: config.accessKeyId,
            [AwsKmsDriver.SECRET_ACCESS_KEY]: config.secretAccessKey,
            [AwsKmsDriver.PROFILE]: config.profile,
            [AwsKmsDriver.ROLE_ARN]: config.roleArn,
            [AwsKmsDriver.ROLE_SESSION_NAME]: config.roleSessionName,
            [AwsKmsDriver.ROLE_EXTERNAL_ID]: config.roleExternalId,
        }),
        azure: (config) => ({
            [AzureKmsDriver.TENANT_ID]: config.tenantId,
            [AzureKmsDriver.CLIENT_ID]: config.clientId,
            [AzureKmsDriver.CLIENT_SECRET]: config.clientSecret,
            [AzureKmsDriver.ENCRYPT_AZURE_KEY_VERSION_SAVE]: config.saveKeyVersion?.toString(),
        }),
        gcp: (config) => ({
            [GcpKmsDriver.ACCOUNT_TYPE]: config.accountType,
            [GcpKmsDriver.CLIENT_ID]: config.clientId,
            [GcpKmsDriver.CLIENT_EMAIL]: config.clientEmail,
            [GcpKmsDriver.PRIVATE_KEY_ID]: config.privateKeyId,
            [GcpKmsDriver.PRIVATE_KEY]: config.privateKey,
        }),
        hcvault: (config) => ({
            [HcVaultDriver.TOKEN_ID]: config.tokenId,
            [HcVaultDriver.NAMESPACE]: config.namespace,
            [HcVaultDriver.APPROLE_ROLE_ID]: config.approleRoleId,
            [HcVaultDriver.APPROLE_SECRET_ID]: config.approleSecretId,
        }),
        local: (config) => ({
            [LocalKmsDriver.SECRET]: config.secret,
        }),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { RuleExecutors };
