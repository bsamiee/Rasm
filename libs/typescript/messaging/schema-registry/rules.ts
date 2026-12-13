import { type AwsKmsDriver, clearKmsClients, type EncryptionExecutor, type FieldEncryptionExecutor, getKmsDriver, type RuleAction, type RuleExecutor, type RuleOverride, RuleRegistry } from '@confluentinc/schemaregistry';
import { Array, Clock, Context, Effect, Layer, Option, Schema } from 'effect';
import { SchemaRegistryError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const RuleConfig = Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.RedactedFromValue(Schema.String)]));
const encodeRuleConfig = Schema.encodeEffect(RuleConfig);

// --- [SERVICES] ------------------------------------------------------------------------

class Rules extends Context.Service<Rules>()('@rasm/schema-registry/rules', {
    make: Effect.fnUntraced(function* ({
        executors = [],
        encryption = [],
        kms = [],
        actions = [],
        overrides = [],
        ruleConfig = {},
    }: {
        readonly executors?: readonly RuleExecutor[];
        readonly encryption?: readonly (typeof FieldEncryptionExecutor | typeof EncryptionExecutor)[];
        readonly kms?: readonly Pick<typeof AwsKmsDriver, 'PREFIX' | 'register'>[];
        readonly actions?: readonly RuleAction[];
        readonly overrides?: readonly RuleOverride[];
        readonly ruleConfig?: typeof RuleConfig.Type;
    } = {}) {
        const clock = yield* Clock.Clock;
        const configuration = SchemaRegistryError.from({ _tag: 'Configuration' }, RuleRegistry.name);
        yield* Effect.forEach(kms, (driver) => Effect.try({ try: () => Option.getOrElse(Option.liftThrowable(getKmsDriver)(driver.PREFIX), () => driver.register()), catch: SchemaRegistryError.from({ _tag: 'Configuration' }, driver.PREFIX) }), { discard: true });
        const registry = yield* Effect.acquireRelease(
            Effect.try({
                try: () => {
                    const rules = new RuleRegistry();
                    [...encryption.map((Executor) => new Executor({ now: () => clock.currentTimeMillisUnsafe() })), ...executors].forEach((executor) => rules.registerExecutor(executor));
                    actions.forEach((action) => rules.registerAction(action));
                    overrides.forEach((override) => rules.registerOverride(override));
                    return rules;
                },
                catch: configuration,
            }),
            (rules) =>
                Effect.forEach([...rules.getExecutors(), ...rules.getActions()], (rule) => Effect.ignore(Effect.tryPromise({ try: () => Promise.try(() => rule.close()), catch: configuration }), { log: 'Warn' }), { concurrency: 'unbounded', discard: true }).pipe(
                    Effect.andThen(Effect.sync(() => rules.clear())),
                    Effect.andThen(Array.isReadonlyArrayNonEmpty(kms) ? Effect.sync(clearKmsClients) : Effect.void),
                ),
        );
        return { registry, ruleConfig: yield* Effect.orDie(encodeRuleConfig(ruleConfig)) };
    }),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerRegistryRules = (options?: Parameters<typeof Rules.make>[0]) => Layer.effect(Rules, Rules.make(options));

// --- [EXPORTS] -------------------------------------------------------------------------

export { layerRegistryRules, Rules };
