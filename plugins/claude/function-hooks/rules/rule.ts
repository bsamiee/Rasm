import { run } from '@rasm/process/run';
import { type Array, Effect, Option, type Path } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const covers = (path: Path.Path, folder: string, file: string) => Option.isSome(path.resolveWithin(folder, path.relative(folder, file)));
const execute = (cwd: string) => (argv: Array.NonEmptyReadonlyArray<string>) =>
    run(argv, { cwd }).pipe(
        Effect.map(({ stdout }) => Option.some(stdout)),
        Effect.catchTag('ExitError', () => Effect.succeed(Option.none<string>())),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { covers, execute };
