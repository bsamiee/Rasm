import { dirname, join } from 'node:path';
import { parseArgs } from 'node:util';
import { hashArray } from '@nx/devkit';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Effect, FileSystem, Option, Predicate, Schema, String } from 'effect';
import { CMakeTree } from '#/cmake-tree';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const installExecutor = executor(
    Schema.Struct({ tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }), step: CMakeTree.PresetStep.annotate({ description: 'Configure preset (and optional cmake --build arguments) installed from' }) }).annotate({
        description: 'Builds a project and installs its build folder, replacing each installed file whole and removing those an earlier install of the same prefix wrote and no project installs any more',
    }),
    function* ({ tree, step, __unparsed__: flags }, { host, root, project, nxJsonConfiguration }) {
        const fs = yield* FileSystem.FileSystem;
        const { prefix, staged } = yield* new CMakeTree({ workspaceRoot: root, tree }).stage(project, step, flags);
        const { component } = parseArgs({ args: [...flags], strict: false, options: { component: { type: 'string' } } }).values;
        const target = join(yield* Config.String('DESTDIR').pipe(Config.withDefault('')), prefix);
        const installs = join(root, NxWorkspace.cacheRoot(root, nxJsonConfiguration), 'cmake', 'install');
        const record = join(installs, hashArray([target]), [NxWorkspace.slug(project.name), ...Array.liftPredicate(Predicate.isString)(component)].join('-'));
        yield* host(
            Effect.gen(function* () {
                const files = yield* install.files(staged);
                const readRecord = (file: string) => Effect.map(NxWorkspace.readOptional(file), (text) => Option.toArray(text).flatMap(String.split('\n')).filter(String.isNonEmpty));
                const others = yield* Effect.forEach(
                    (yield* NxWorkspace.listOptional(dirname(record))).map((name) => join(dirname(record), name)).filter((file) => file !== record),
                    readRecord,
                );
                const obsoleteFiles = Array.difference(yield* readRecord(record), [...files, ...others.flat()]);
                yield* install([...files.map((file) => [join(staged, file), join(target, file)] as const), ...obsoleteFiles.map((file) => [undefined, join(target, file)] as const)]);
                yield* fs.makeDirectory(dirname(record), { recursive: true });
                yield* fs.writeFileString(record, `${files.join('\n')}\n`);
            }),
            Effect.gen(function* () {
                const installFolder = join(installs, project.name);
                yield* install([[staged, installFolder]]);
                return {
                    command: [
                        'sh',
                        '-ec',
                        `mkdir -p "$DESTDIR$2" "\${3%/*}"\nearlier=$(cat "$3" 2>/dev/null || :)\n(cd "$1" && find . ! -type d | cut -c3-) > "$3"\nprintf '%s\\n' "$earlier" | while IFS= read -r file; do [ -z "$file" ] || grep -qxF -- "$file" "\${3%/*}"/* || rm -f "$DESTDIR$2/$file"; done\ncp -R "$1"/. "$DESTDIR$2"/`,
                        'sh',
                        installFolder,
                        prefix,
                        record,
                    ],
                };
            }),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installExecutor };
