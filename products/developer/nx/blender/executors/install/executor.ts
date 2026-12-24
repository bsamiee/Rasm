import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Config, Console, Effect, Option, Path, Schema, String } from 'effect';
import { Manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

const Status = Schema.Literals(['Installed', 'Reinstalled']);
const Failed = Schema.is(Schema.TemplateLiteral([Schema.Literals(['ERROR ', 'FATAL_ERROR ', 'Error: ']), Schema.String]));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const install = executor(
    Schema.Struct({ blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender' })) }).annotate({
        description: 'Installs the packed Blender extension archive matching the host platform through blender --command extension install-file',
    }),
    function* ({ blenderBin, __unparsed__ }, { files, project, root, targetName = 'install' }) {
        const [path, environment] = yield* Effect.all([Path.Path, Config.option(Config.NonEmptyString('BLENDER_BIN'))]);
        const [declared, built] = yield* Effect.all([NxWorkspace.decodeFile(Manifest, path.join(project.data.root, Manifest.file), { root, ...Manifest.decoding }), files], { concurrency: 'unbounded' });
        const binary = blenderBin ?? Option.getOrElse(environment, () => 'blender');
        const installed = Schema.is(Schema.TemplateLiteral(['STATUS ', Status, ' "', declared.id, '"']));
        const archive = yield* declared.archive(root, built, `${project.name}:${targetName}`);
        const enable = __unparsed__.some((arg) => arg === '-e' || arg === '--enable') ? [] : ['--enable'];
        const { stdout, stderr } = yield* run([binary, '--offline-mode', '--command', 'extension', 'install-file', '--repo', 'user_default', ...enable, ...__unparsed__, archive], { cwd: root });
        const output = String.trim(`${stdout}\n${stderr}`);
        const reported = [...String.linesIterator(output)];
        yield* reported.some(installed) && !reported.some(Failed) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: output }, archive));
        yield* Console.log(`installed: ${archive} through ${binary} --command extension install-file`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
