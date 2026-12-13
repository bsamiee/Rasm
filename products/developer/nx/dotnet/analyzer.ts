import { dirname, format, parse } from 'node:path';
import { fileURLToPath } from 'node:url';
import { run } from '@rasm/process/child/run';
import { Effect, FileSystem, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACKAGED = fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll'));
const PROJECT = format({ dir: dirname(dirname(PACKAGED)), name: parse(PACKAGED).name, ext: '.csproj' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveAnalyzer = (cwd: string) =>
    FileSystem.FileSystem.use((fs) => fs.exists(PROJECT)).pipe(
        Effect.flatMap((editable) =>
            editable
                ? Effect.map(run(['dotnet', 'build', PROJECT, '--configuration', 'Release', '-target:Build', '-getProperty:TargetPath'], { cwd }), ({ stdout }) => String.trim(stdout))
                : Effect.succeed(PACKAGED),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Analyzer = Object.assign(resolveAnalyzer, { packaged: PACKAGED, project: PROJECT, sources: '{*.csproj,**/*.cs,packages.lock.json}' });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Analyzer };
