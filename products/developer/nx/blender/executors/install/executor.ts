import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Config, Console, Effect, FileSystem, Option, Path, Predicate, Schema, String } from 'effect';
import { Manifest } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REPOSITORY = 'user_default';
const DIRECTORY = 'REPOSITORY ';

// --- [MODELS] --------------------------------------------------------------------------

const Status = Schema.Literals(['Installed', 'Reinstalled']);
const Failed = Schema.is(Schema.TemplateLiteral([Schema.Literals(['ERROR ', 'FATAL_ERROR ', 'Error: ']), Schema.String]));
const RepositoryDirectory = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.NonEmptyString));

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
        const declared = yield* Manifest.parse(yield* fs.readFileString(path.resolve(root, manifest)), manifest);
        const binary = blenderBin ?? Option.getOrElse(environment, () => 'blender');
        const installed = Schema.is(Schema.TemplateLiteral(['STATUS ', Status, ' "', declared.id, '"']));
        const subject = `${project.name}:${targetName}`;
        const [archive] = yield* declared.archives(root, yield* files, subject).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of({ _tag: 'Ambiguous', candidates }, subject)));
        const nativeInstall = (flags: readonly string[], options: readonly string[], env?: { readonly [name: string]: string }) =>
            run([binary, ...flags, '--command', 'extension', 'install-file', '--repo', REPOSITORY, ...options, archive], { cwd: root, env }).pipe(
                Effect.flatMap(({ stdout, stderr }) => {
                    const output = String.trim(`${stdout}\n${stderr}`);
                    const reported = [...String.linesIterator(output)];
                    return reported.some(installed) && !reported.some(Failed) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: output }, archive));
                }),
            );
        if (declared.document['type'] === 'add-on') {
            const stage = yield* fs.makeTempDirectoryScoped();
            const extensions = path.join(stage, 'extensions');
            const stagedRepo = path.join(extensions, REPOSITORY);
            const options = __unparsed__.filter((arg) => arg !== '-e' && !(arg.startsWith('--e') && '--enable'.startsWith(arg)));
            yield* fs.makeDirectory(stagedRepo, { recursive: true });
            yield* nativeInstall(['--factory-startup', '--offline-mode'], options, {
                BLENDER_USER_RESOURCES: stage,
                BLENDER_USER_CONFIG: path.join(stage, 'config'),
                BLENDER_USER_EXTENSIONS: extensions,
                BLENDER_USER_SCRIPTS: path.join(stage, 'scripts'),
            });
            const python = [binary, '--background', '--python-exit-code', '1', '--python-expr'] as const;
            const locate = [
                'import bpy, json',
                'repos = bpy.context.preferences.extensions.repos',
                `directory = next((repo.directory for repo in repos if repo.module == ${JSON.stringify(REPOSITORY)} and repo.enabled and repo.source == 'USER'), None)`,
                `print(${JSON.stringify(DIRECTORY)} + json.dumps(directory))`,
            ].join('\n');
            const { stdout: repositories } = yield* run([...python, locate], { cwd: root });
            const directory = [...String.linesIterator(repositories)].find((line) => line.startsWith(DIRECTORY));
            const destination = yield* Effect.fromOption(
                Option.filter(RepositoryDirectory(directory?.slice(DIRECTORY.length)), path.isAbsolute),
                () => NxError.of({ _tag: 'Missing', expected: `directory of the Blender repository ${REPOSITORY}` }, archive),
            );
            const delivery = yield* Effect.promise(() => import('@rasm/nx/delivery/install'));
            yield* delivery.install([[path.join(stagedRepo, declared.id), path.join(destination, declared.id)]]);
            const save = options.some((arg) => arg.startsWith('--n') && '--no-prefs'.startsWith(arg)) ? [] : ["    if 'FINISHED' not in bpy.ops.wm.save_userpref():", "        raise RuntimeError('Could not save Blender preferences')"];
            const enable = [
                'import addon_utils, bpy',
                `module = ${JSON.stringify(`bl_ext.${REPOSITORY}.${declared.id}`)}`,
                'if not addon_utils.check(module)[1]:',
                "    if 'FINISHED' not in bpy.ops.preferences.addon_enable(module=module):",
                "        raise RuntimeError(f'Could not enable {module}')",
                ...save,
            ].join('\n');
            yield* run([...python, enable], { cwd: root });
        } else {
            yield* nativeInstall([], ['--enable', ...__unparsed__]);
        }
        yield* Console.log(`installed: ${archive} through ${binary} --command extension install-file`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
