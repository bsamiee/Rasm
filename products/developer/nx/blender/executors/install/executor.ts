import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Config, Console, Effect, FileSystem, Option, Path, Predicate, Schema, String } from 'effect';
import type { ChildProcess } from 'effect/process';
import { Manifest } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REPOSITORY = 'user_default';
const DIRECTORY = 'REPOSITORY ';
const ARGUMENTS = "sys.argv[sys.argv.index('--') + 1:]";
const LOCATE = ['import bpy, json, sys', `marker, module = ${ARGUMENTS}`, "directory = next((repo.directory for repo in bpy.context.preferences.extensions.repos if repo.module == module and repo.enabled and repo.source == 'USER'), None)", 'print(marker + json.dumps(directory))'].join('\n');
const ENABLE = [
    'import addon_utils, bpy, sys',
    `module, *read_only = ${ARGUMENTS}`,
    'if not addon_utils.check(module)[1]:',
    "    if 'FINISHED' not in bpy.ops.preferences.addon_enable(module=module):",
    "        raise RuntimeError(f'Could not enable {module}')",
    "    if not read_only and 'FINISHED' not in bpy.ops.wm.save_userpref():",
    "        raise RuntimeError('Could not save Blender preferences')",
].join('\n');

// --- [MODELS] --------------------------------------------------------------------------

const Status = Schema.Literals(['Installed', 'Reinstalled']);
const Failed = Schema.is(Schema.TemplateLiteral([Schema.Literals(['ERROR ', 'FATAL_ERROR ', 'Error: ']), Schema.String]));
const Located = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([DIRECTORY, Schema.String]));
const RepositoryDirectory = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.NonEmptyString));

// --- [OPERATIONS] ----------------------------------------------------------------------

const abbreviates = (arg: string, flag: string) => arg.length > 2 && flag.startsWith(arg);

// --- [COMPOSITION] ---------------------------------------------------------------------

const install = executor(
    Schema.Struct({
        blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender' })),
    }).annotate({
        description: 'Installs the packed Blender extension archive matching the host platform through blender --command extension install-file',
    }),
    function* ({ blenderBin, __unparsed__ }, { files, project, root, targetName = 'install' }) {
        const [fs, path, environment] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_BIN'))]);
        const manifest = path.join(project.data.root, Manifest.file);
        const declared = yield* NxWorkspace.decodeFile(Manifest, manifest, { root, ...Manifest.decoding });
        const binary = blenderBin ?? Option.getOrElse(environment, () => 'blender');
        const installed = Schema.is(Schema.TemplateLiteral(['STATUS ', Status, ' "', declared.id, '"']));
        const subject = `${project.name}:${targetName}`;
        const [archive] = yield* declared.archives(root, yield* files, subject).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of({ _tag: 'Ambiguous', candidates }, subject)));
        const nativeInstall = (flags: readonly string[], options: readonly string[], env?: ChildProcess.CommandOptions['env']) =>
            run([binary, ...flags, '--command', 'extension', 'install-file', '--repo', REPOSITORY, ...options, archive], { cwd: root, env }).pipe(
                Effect.flatMap(({ stdout, stderr }) => {
                    const output = String.trim(`${stdout}\n${stderr}`);
                    const reported = [...String.linesIterator(output)];
                    return reported.some(installed) && !reported.some(Failed) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: output }, archive));
                }),
            );
        const python = (script: string, ...args: readonly string[]) => run([binary, '--background', '--python-exit-code', '1', '--python-expr', script, '--', ...args], { cwd: root });
        const staged = Effect.gen(function* () {
            const stage = yield* fs.makeTempDirectoryScoped();
            const extensions = path.join(stage, 'extensions');
            const repository = path.join(extensions, REPOSITORY);
            const options = __unparsed__.filter((arg) => arg !== '-e' && !abbreviates(arg, '--enable'));
            yield* fs.makeDirectory(repository, { recursive: true });
            yield* nativeInstall(['--factory-startup', '--offline-mode'], options, {
                BLENDER_USER_RESOURCES: stage,
                BLENDER_USER_CONFIG: path.join(stage, 'config'),
                BLENDER_USER_EXTENSIONS: extensions,
                BLENDER_USER_SCRIPTS: path.join(stage, 'scripts'),
            });
            const destination = yield* python(LOCATE, DIRECTORY, REPOSITORY).pipe(
                Effect.flatMap(({ stdout }) =>
                    Effect.fromOption(
                        Array.findFirst(String.linesIterator(stdout), (line) =>
                            Located(line).pipe(
                                Option.flatMap(([, json]) => RepositoryDirectory(json)),
                                Option.filter(path.isAbsolute),
                            ),
                        ),
                        () => NxError.of({ _tag: 'Missing', expected: `directory of the Blender repository ${REPOSITORY}` }, archive),
                    ),
                ),
            );
            yield* Effect.flatMap(
                Effect.promise(() => import('@rasm/nx/delivery/install')),
                (delivery) => delivery.install([[path.join(repository, declared.id), path.join(destination, declared.id)]]),
            );
            yield* python(ENABLE, `bl_ext.${REPOSITORY}.${declared.id}`, ...options.filter((arg) => abbreviates(arg, '--no-prefs')));
        });
        yield* declared.type === 'add-on' ? staged : nativeInstall([], ['--enable', ...__unparsed__]);
        yield* Console.log(`installed: ${archive} through ${binary} --command extension install-file`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
