import { type AwsKmsDriver, clearKmsClients, type EncryptionExecutor, type FieldEncryptionExecutor, getKmsDriver, type RuleAction, type RuleExecutor, type RuleOverride, RuleRegistry } from '@confluentinc/schemaregistry';
import { Clock, Effect, Option } from 'effect';
import { SchemaRegistryError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuse = SchemaRegistryError.from({ _tag: 'Configuration' }, RuleRegistry.name);

const openRules = Effect.fnUntraced(function* ({
    executors = [],
    encryption = [],
    kms = [],
    actions = [],
    overrides = [],
}: {
    readonly executors?: readonly RuleExecutor[] | undefined;
    readonly encryption?: readonly (typeof FieldEncryptionExecutor | typeof EncryptionExecutor)[] | undefined;
    readonly kms?: readonly Pick<typeof AwsKmsDriver, 'PREFIX' | 'register'>[] | undefined;
    readonly actions?: readonly RuleAction[] | undefined;
    readonly overrides?: readonly RuleOverride[] | undefined;
}) {
    const clock = yield* Clock.Clock;
    const registry = new RuleRegistry();
    const hold = <Rule extends RuleExecutor | RuleAction>(rule: Rule, register: (rule: Rule) => void) => Effect.acquireRelease(Effect.try({ try: () => register(rule), catch: refuse }), () => Effect.ignore(Effect.tryPromise({ try: () => Promise.try(() => rule.close()), catch: refuse }), { log: 'Warn' }));
    const provide = (driver: (typeof kms)[number]) => Effect.try({ try: () => Option.isNone(Option.liftThrowable(getKmsDriver)(driver.PREFIX)) && driver.register(), catch: SchemaRegistryError.from({ _tag: 'Configuration' }, driver.PREFIX) });
    yield* Effect.forEach(kms, (driver) => Effect.acquireRelease(provide(driver), () => Effect.sync(clearKmsClients)), { discard: true });
    yield* Effect.forEach([...encryption.map((Executor) => new Executor({ now: () => clock.currentTimeMillisUnsafe() })), ...executors], (executor) => hold(executor, (rule) => registry.registerExecutor(rule)), { discard: true });
    yield* Effect.forEach(actions, (action) => hold(action, (rule) => registry.registerAction(rule)), { discard: true });
    overrides.forEach((override) => registry.registerOverride(override));
    return registry;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openRules };
