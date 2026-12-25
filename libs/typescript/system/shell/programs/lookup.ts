import { Array, Cache, Combiner, Duration, Effect, Equal, Exit, type FileSystem, Option, Record, Schema } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import type { ShellError } from '#/errors';
import { Carapace } from '#/programs/carapace';
import { manifest } from '#/programs/catalog/manifest';
import { Usage } from '#/programs/usage';
import { usageOverrides } from '#/programs/usage-overrides';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownEffect(Usage);
const merged = Option.makeReducer(Combiner.make((base: Usage, over: Usage) => base.merge(over)));
const lasting = <A, E>(exit: Exit.Exit<A, E>): Duration.Input => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);

const lookup = Effect.fnUntraced(function* (rows: readonly (typeof Usage.Encoded)[]) {
    const services = yield* Effect.context<FileSystem.FileSystem | ChildProcessSpawner.ChildProcessSpawner>();
    const named = Map.groupBy(
        (yield* Effect.forEach([...usageOverrides, ...rows], (row) => decode(row))).flatMap((usage) => [usage.name, ...usage.aliases].map((name) => ({ name, usage }))),
        ({ name }) => name,
    );
    const installed = yield* Carapace.installed.pipe(
        Effect.map((found) => Option.map(found, (release) => ({ completers: release.completers, isBundled: release.version === manifest.version && Equal.equals(Carapace.groups(release), manifest.groups) }))),
        Effect.cachedWithTTL(lasting),
    );
    const bundled = (program: string) =>
        Record.get(manifest.programs, program).pipe(
            Option.flatMap((chunk) => Record.get(manifest.chunks[chunk], program)),
            Option.match({ onNone: () => Effect.succeedNone, onSome: (row) => decode(row).pipe(Effect.orDie, Effect.asSome) }),
        );
    const usages = yield* Cache.makeWith(
        Effect.fnUntraced(function* (program: string) {
            const release = yield* installed;
            const variants = Option.flatMap(release, ({ completers }) => Record.get(completers, program));
            const isCarried =
                Option.isNone(release) ||
                Option.exists(release, ({ isBundled }) => isBundled) ||
                Option.exists(
                    variants,
                    Array.every(({ group }) => group === 'bridge'),
                );
            const described = isCarried ? bundled(program) : Carapace.describe(program);
            const builtin = Option.isSome(release) && Option.isNone(variants) ? Option.none<Usage>() : yield* described;
            const userSpecs = yield* Carapace.userSpecs(Option.getOrElse(variants, () => []));
            return merged.combineAll([builtin, ...userSpecs.map(Option.some), ...(named.get(program) ?? []).map(({ usage }) => Option.some(usage))]);
        }, Effect.provide(services)),
        { capacity: Infinity, timeToLive: lasting },
    );
    return (program: string): Effect.Effect<Option.Option<Usage>, ShellError> => Cache.get(usages, program);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { lookup };
