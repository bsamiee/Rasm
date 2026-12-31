import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Config, Console, Effect, Option, Path, Schema, String } from 'effect';
import { BlenderManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const FAILURES = ['ERROR ', 'FATAL_ERROR ', 'Error: '] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Status = Schema.Literals(['Installed', 'Reinstalled']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const Failed = Schema.is(Schema.TemplateLiteral([Schema.Literals(FAILURES), Schema.String]));

// --- [COMPOSITION] ---------------------------------------------------------------------

const installExecutor = executor(
    Schema.Struct({ blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender' })) }).annotate({
        description: 'Installs the packed Blender extension archive matching the host platform through blender --command extension install-file',
    }),
    function* ({ blenderBin, __unparsed__ }, { files, host, project, root, targetName = 'install' }) {
        const [path, environment] = yield* Effect.all([Path.Path, Config.option(Config.NonEmptyString('BLENDER_BIN'))]);
        const [declared, builtFiles] = yield* Effect.all([NxWorkspace.decodeFile(BlenderManifest, path.join(project.data.root, BlenderManifest.file), { root, ...BlenderManifest.decoding }), files], { concurrency: 'unbounded' });
        const binary = blenderBin ?? Option.getOrElse(environment, () => 'blender');
        const installed = Schema.is(Schema.TemplateLiteral(['STATUS ', Status, ' "', declared.id, '"']));
        const archive = yield* declared.findArchive(root, builtFiles, `${project.name}:${targetName}`);
        const enable = __unparsed__.some((arg) => arg === '-e' || arg === '--enable') ? [] : ['--enable'];
        const command = [binary, '--offline-mode', '--command', 'extension', 'install-file', '--repo', 'user_default', ...enable, ...__unparsed__, archive] as const;
        yield* host(
            Effect.gen(function* () {
                const { stdout, stderr } = yield* runProcess(command, { cwd: root });
                const output = String.trim(`${stdout}\n${stderr}`);
                const reported = [...String.linesIterator(output)];
                yield* reported.some(installed) && !reported.some(Failed) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: output }, archive));
                yield* Console.log(`installed: ${archive} through ${binary} --command extension install-file`);
            }),
            Effect.succeed({
                command: [
                    'sh',
                    '-c',
                    `statuses=$1 failures=$2; shift 2; output=$("$@" 2>&1); ended=$?; printf '%s\\n' "$output"; [ "$ended" -eq 0 ] && printf '%s\\n' "$output" | grep -Fxq -e "$statuses" && ! printf '%s\\n' "$output" | grep -Eq -e "$failures"`,
                    'sh',
                    Status.literals.map((status) => `STATUS ${status} "${declared.id}"`).join('\n'),
                    FAILURES.map((prefix) => `^${prefix}`).join('\n'),
                    ...command,
                ],
            }),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installExecutor };
