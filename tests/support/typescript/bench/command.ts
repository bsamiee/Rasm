import { dirname, join } from 'node:path';
import process from 'node:process';
import { Hyperfine } from '@rasm/benchmark/hyperfine';
import { Array, Cause, Effect, FileSystem, Record, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Flags = Parameters<typeof Hyperfine.measure>[1];
type Row<E = unknown> = Pick<Flags, 'name' | 'runs' | 'setup' | 'prepare' | 'input'> & { readonly argv: readonly [string, ...string[]]; readonly profile?: Record.ReadonlyRecord<string, string>; readonly oracle: (output: string, name: string) => Effect.Effect<void, E, FileSystem.FileSystem> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEPT = /^(?:HOME|LANG|LC_ALL|PATH|USER|UV_[A-Z_]+|CARGO_HOME|RUSTUP_HOME)$/v;
const TIMED = { default: true, update: true, profile: false, smoke: false } as const;
const WARMUP = 3;

// --- [OPERATIONS] ----------------------------------------------------------------------

const slug = (name: string): string => name.replaceAll(/[^\w\-.=]+/gv, '-');
const reported = <E>(failures: Array.NonEmptyReadonlyArray<E>) => Effect.failCause(Cause.fromReasons(Array.map(failures, Cause.makeFailReason)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const CommandSession = {
    open: Effect.fnUntraced(function* ({ mode, profiles }: { readonly mode: keyof typeof TIMED; readonly profiles: string }) {
        const fs = yield* FileSystem.FileSystem;
        const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-commands-' });
        const timed = TIMED[mode];
        const fixed = { ...Record.filter(process.env, (_, key) => KEPT.test(key)), LANG: 'C.UTF-8', TMPDIR: scratch };
        const hyperfine = <E>(row: Row<E>, flags: Pick<Flags, 'runs' | 'warmup' | 'output'>, added: Record.ReadonlyRecord<string, string> = {}) => Hyperfine.measure(row.argv, { ...Struct.pick(row, ['name', 'setup', 'prepare', 'input']), ...flags, cwd: scratch, env: { ...fixed, ...added } });
        const traced = Effect.fnUntraced(function* <E>(row: Row<E>) {
            const output = join(scratch, 'oracle', `${slug(row.name)}.txt`);
            yield* fs.makeDirectory(dirname(output), { recursive: true });
            yield* hyperfine(row, { runs: 1, output });
            yield* Effect.flatMap(fs.readFileString(output), (text) => row.oracle(text, row.name));
            yield* mode === 'profile' && row.profile !== undefined ? fs.makeDirectory(profiles, { recursive: true }).pipe(Effect.andThen(hyperfine(row, { runs: 1, output: join(profiles, `${slug(row.name)}.txt`) }, row.profile))) : Effect.void;
        });
        return {
            scratch,
            measure: Effect.fnUntraced(function* <E>(rows: Array.NonEmptyReadonlyArray<Row<E>>) {
                yield* Effect.validate(rows, traced, { discard: true }).pipe(Effect.catch(reported));
                const measured = yield* Effect.validate(rows, (row) => hyperfine(row, timed ? { runs: row.runs, warmup: WARMUP } : { runs: 1 })).pipe(Effect.catch(reported));
                return Array.flatten(measured);
            }),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandSession };
