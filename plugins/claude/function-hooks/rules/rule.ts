import { run } from '@rasm/process';
import { type Array, Effect, Option, type Path } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const covers = (path: Path.Path, folder: string, file: string) => Option.isSome(path.resolveWithin(folder, path.relative(folder, file)));
const execute = (cwd: string) => (argv: Array.NonEmptyReadonlyArray<string>) => run(argv, { cwd }).pipe(Effect.catchTag('ExitError', (exited) => Effect.succeed(exited)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { covers, execute };
