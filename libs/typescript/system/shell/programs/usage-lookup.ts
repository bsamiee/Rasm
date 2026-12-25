import { Cache, Combiner, Duration, Effect, Equal, Exit, type FileSystem, Option, Record, Schema } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import type { ShellError } from '#/errors';
import { Carapace } from '#/programs/carapace';
import { manifest } from '#/programs/catalog/manifest';
import { Usage } from '#/programs/usage';
import { usageOverrides } from '#/programs/usage-overrides';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownEffect(Usage);
const usageReducer = Option.makeReducer(Combiner.make((base: Usage, over: Usage) => base.merge(over)));
const timeToLiveOf = <A, E>(exit: Exit.Exit<A, E>): Duration.Input => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);

const makeUsageLookup = Effect.fnUntraced(function* (rows: readonly (typeof Usage.Encoded)[]) {
    const services = yield* Effect.context<FileSystem.FileSystem | ChildProcessSpawner.ChildProcessSpawner>();
    const usagesByName = Map.groupBy(
        (yield* Effect.forEach([...usageOverrides, ...rows], (row) => decode(row))).flatMap((usage) => [usage.name, ...usage.aliases].map((name) => ({ name, usage }))),
        ({ name }) => name,
    );
    const installed = yield* Carapace.installed.pipe(
        Effect.map((found) => Option.map(found, (release) => ({ completers: release.completers, isBundled: release.version === manifest.version && Equal.equals(Carapace.groups(release), manifest.groups) }))),
        Effect.cachedWithTTL(timeToLiveOf),
    );
    const readBundled = (program: string) =>
        Record.get(manifest.programs, program).pipe(
            Option.flatMap((chunk) => Record.get(manifest.chunks[chunk], program)),
            Option.match({ onNone: () => Effect.succeedNone, onSome: (row) => decode(row).pipe(Effect.orDie, Effect.asSome) }),
        );
    const usages = yield* Cache.makeWith(
        Effect.fnUntraced(function* (program: string) {
            const release = yield* installed;
            const variants = Option.getOrElse(
                Option.flatMap(release, ({ completers }) => Record.get(completers, program)),
                () => [],
            );
            const isCarried = Option.exists(release, ({ isBundled }) => isBundled) || variants.every(({ group }) => group === 'bridge');
            const described = yield* isCarried ? Effect.succeedNone : Carapace.describe(program);
            const builtin = yield* Option.match(described, { onNone: () => readBundled(program), onSome: Effect.succeedSome });
            const userSpecs = yield* Carapace.userSpecs(variants);
            return usageReducer.combineAll([builtin, ...userSpecs.map(Option.some), ...(usagesByName.get(program) ?? []).map(({ usage }) => Option.some(usage))]);
        }, Effect.provide(services)),
        { capacity: Infinity, timeToLive: timeToLiveOf },
    );
    return (program: string): Effect.Effect<Option.Option<Usage>, ShellError> => Cache.get(usages, program);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeUsageLookup };
