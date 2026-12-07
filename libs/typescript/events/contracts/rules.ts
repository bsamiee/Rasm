import { type AwsKmsDriver, CelExecutor, CelFieldExecutor, clearKmsClients, EncryptionExecutor, FieldEncryptionExecutor, getKmsDriver, JsonataExecutor, type RuleAction, type RuleExecutor, type RuleOverride, RuleRegistry } from '@confluentinc/schemaregistry';
import { Array, Clock, Context, Effect, Layer, Option, Schema } from 'effect';
import { ContractError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface RuleExecutorsConfig {
    readonly cel?: boolean | undefined;
    readonly jsonata?: boolean | undefined;
    readonly encryption?:
        | {
              readonly field?: boolean | undefined;
              readonly message?: boolean | undefined;
              readonly kms?: readonly Pick<typeof AwsKmsDriver, 'PREFIX' | 'register'>[] | undefined;
          }
        | undefined;
    readonly executors?: readonly RuleExecutor[] | undefined;
    readonly actions?: readonly RuleAction[] | undefined;
    readonly overrides?: readonly RuleOverride[] | undefined;
    readonly ruleConfig?: typeof RuleConfig.Type | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

const RuleConfig = Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.RedactedFromValue(Schema.String)]));

// --- [SERVICES] ------------------------------------------------------------------------

class RuleExecutors extends Context.Service<RuleExecutors>()('@rasm/event-contracts/rules/RuleExecutors', {
    make: Effect.fnUntraced(function* ({ cel, jsonata, encryption: { field = true, message = false, kms = [] } = { field: false }, executors = [], actions = [], overrides = [], ruleConfig = {} }: RuleExecutorsConfig) {
        const clock = yield* Clock.Clock;
        const encryptionClock = { now: () => clock.currentTimeMillisUnsafe() };
        const configuration = ContractError.of({ _tag: 'Configuration' }, RuleRegistry.name);
        yield* Effect.forEach(kms, (driver) => Effect.try({ try: () => Option.getOrElse(Option.liftThrowable(getKmsDriver)(driver.PREFIX), () => driver.register()), catch: ContractError.of({ _tag: 'Configuration' }, driver.PREFIX) }), { discard: true });
        const registry = yield* Effect.acquireRelease(
            Effect.try({
                try: () => {
                    const rules = new RuleRegistry();
                    [...(cel === true ? [new CelExecutor(), new CelFieldExecutor()] : []), ...(jsonata === true ? [new JsonataExecutor()] : []), ...(field ? [new FieldEncryptionExecutor(encryptionClock)] : []), ...(message ? [new EncryptionExecutor(encryptionClock)] : []), ...executors].forEach((executor) => {
                        rules.registerExecutor(executor);
                    });
                    actions.forEach((action) => {
                        rules.registerAction(action);
                    });
                    overrides.forEach((override) => {
                        rules.registerOverride(override);
                    });
                    return rules;
                },
                catch: configuration,
            }),
            (opened) =>
                Effect.forEach([...opened.getExecutors(), ...opened.getActions()], (rule) => Effect.ignore(Effect.try({ try: rule.close.bind(rule), catch: configuration })), { discard: true }).pipe(
                    Effect.andThen(Effect.sync(() => opened.clear())),
                    Effect.andThen(Effect.when(Effect.sync(clearKmsClients), Effect.succeed(Array.isReadonlyArrayNonEmpty(kms)))),
                ),
        );
        return { registry, ruleConfig };
    }),
}) {
    static readonly RuleConfig = RuleConfig;
    static readonly layer = (config: RuleExecutorsConfig = {}) => Layer.effect(RuleExecutors, RuleExecutors.make(config));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RuleExecutors };
