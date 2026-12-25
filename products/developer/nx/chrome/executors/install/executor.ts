import { dirname, join, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { DevTools } from '@rasm/web-extension/devtools.node';
import { ExtensionManifest } from '@rasm/web-extension/manifest';
import { Array, Cause, Console, Effect, Result, Schema } from 'effect';
import { CommandLine } from 'effect/process';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const installExecutor = executor(Schema.Struct({}).annotate({ description: 'Loads the unpacked Chrome extension build into the running Chrome through chrome-devtools' }), function* (_options, { host, project, root, sources, targetName = 'install' }) {
    const manifests = (yield* sources).filter((file) => posix.basename(file) === ExtensionManifest.file);
    const folders = yield* Effect.filterMapEffect(manifests, (file) => NxWorkspace.decodeFile(ExtensionManifest.Json, file, { root }).pipe(Effect.as(join(root, dirname(file))), Effect.result)).pipe(
        Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`${project.name}:${targetName} finds no ${ExtensionManifest.file} it takes`)),
    );
    const { status, autoConnectFlag, start } = DevTools.daemon;
    yield* host(
        DevTools.connect,
        Result.all([CommandLine.join(status), CommandLine.quote(autoConnectFlag), CommandLine.join(start)]).pipe(
            Effect.fromResult,
            Effect.map(([probe, marker, session]) => ({ command: ['sh', '-c', `${probe} | grep -Fq -e ${marker} || ${session}`] })),
        ),
    );
    yield* Effect.forEach(
        folders,
        (folder) =>
            host(
                Effect.flatMap(DevTools.install(folder), (id) => Console.log(`installed: ${folder} as ${id} in the running Chrome`)),
                Effect.succeed({ command: DevTools.installCommand(folder) }),
            ),
        { discard: true },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { installExecutor };
