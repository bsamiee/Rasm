import { Cache, Combiner, Context, Effect, FileSystem, Option, Record, Schema } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { ShellError } from '#/errors';
import { catalog } from '#/generated/catalog';
import { programs } from '#/generated/programs';
import { Carapace } from '#/programs/carapace';
import { Usage } from '#/programs/usage';
import { usageOverrides } from '#/programs/usage-overrides';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownEffect(Usage);
const merge = Option.makeReducer(Combiner.make((base: Usage, override: Usage) => base.merge(override)));
const lookupContext = Context.omit(FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner);

const lookup = Effect.fnUntraced(function* (rows: readonly (typeof Usage.Encoded)[]) {
    const overrides = yield* Effect.forEach(rows, (row) => decode(row));
    const installed = yield* Effect.cachedWithTTL(Carapace.installed, ShellError.timeToLive);
    const usages = yield* Cache.makeWith(
        Effect.fnUntraced(function* (program: string) {
            const { host, specs } = yield* Option.match(yield* installed, { onNone: () => Effect.succeed({ host: Option.none<Usage>(), specs: [] }), onSome: (release) => release.describe(program, catalog) });
            const builtin = yield* Option.match(host, { onSome: Effect.succeedSome, onNone: () => Record.get(programs, program).pipe(Option.map(decode), Effect.transposeOption, Effect.orDie) });
            const declared = yield* Effect.forEach(
                usageOverrides.filter(({ name, aliases }) => name === program || aliases?.includes(program) === true),
                (row) => decode(row).pipe(Effect.orDie),
            );
            return merge.combineAll([builtin, ...[...specs, ...declared, ...overrides.filter(({ name, aliases }) => name === program || aliases.includes(program))].map(Option.some)]);
        }),
        { capacity: Infinity, timeToLive: ShellError.timeToLive },
    );
    return (program: string): Effect.Effect<Option.Option<Usage>, ShellError> => Cache.get(usages, program).pipe(Effect.updateContext(lookupContext));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { lookup };
