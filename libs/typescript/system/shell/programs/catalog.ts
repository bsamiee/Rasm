import { Array, Cache, Combiner, Duration, Effect, Equal, Exit, flow, Option, pipe, Record, Schema, Struct, Tuple } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import type { ShellError } from '#/error';
import { Carapace } from '#/programs/carapace';
import { signatures } from '#/programs/signatures';
import { Usage } from '#/programs/usage';
import { chunks } from '#/usage/chunks';

// --- [MODELS] --------------------------------------------------------------------------

const Carried = Carapace.mapFields(Struct.assign({ programs: Schema.Record(Schema.String, Schema.Unknown) })).pipe(Schema.NonEmptyArray);
const Usages = Schema.Array(Usage);

// --- [OPERATIONS] ----------------------------------------------------------------------

const merge = (base: Usage, over: Usage) => base.merge(over);
const { combine } = Option.makeReducer(Combiner.make(merge));
const cacheOnSuccess = <A, E>(exit: Exit.Exit<A, E>): Duration.Input => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);

const catalog: (rows?: readonly (typeof Usage.Encoded)[]) => Effect.Effect<(program: string) => Effect.Effect<Option.Option<Usage>, ShellError>, Schema.SchemaError, ChildProcessSpawner.ChildProcessSpawner> = Effect.fnUntraced(function* (rows = []) {
    const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
    const carried = yield* Effect.orDie(Schema.decodeEffect(Carried)(chunks));
    const signed = yield* Schema.decodeEffect(Usages)([...signatures, ...rows]);
    const named = pipe(
        signed.flatMap((row) => Array.cartesian([row.name, ...row.aliases], [row])),
        Array.groupBy(Tuple.get(0)),
        Record.map(flow(Array.map(Tuple.get(1)), (group) => group.reduce(merge))),
    );
    const { version, groups } = Array.headNonEmpty(carried);
    const live = yield* Carapace.release.pipe(Effect.map(Option.filter((installed: Pick<Carapace, 'version' | 'groups'>) => installed.version !== version || !Equal.equals(installed.groups, groups))), Effect.cachedWithTTL(cacheOnSuccess));
    const usages = yield* Cache.makeWith(
        Effect.fnUntraced(
            function* (program: string) {
                const exported = yield* Option.match(yield* live, {
                    onSome: ({ completers }) => (Record.has(completers, program) ? Carapace.describe(program) : Effect.succeedNone),
                    onNone: () => Array.findFirst(carried, flow(Struct.get('programs'), Record.get(program))).pipe(Option.map(Schema.decodeUnknownEffect(Usage)), Effect.transposeOption, Effect.orDie),
                });
                return combine(exported, Record.get(named, program));
            },
            Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner),
        ),
        { capacity: Number.POSITIVE_INFINITY, timeToLive: cacheOnSuccess },
    );
    return (program: string) => Cache.get(usages, program);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { catalog };
