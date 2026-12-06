import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Cause, Effect, FileSystem } from 'effect';
import { CommandLine } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const analyzerRoot = (binary: string) => resolve(dirname(binary), '../../../..');

const rebuildHint = (binary: string, workspaceRoot?: string) => {
    const folder = analyzerRoot(binary);
    const target = (workspaceRoot === undefined ? folder : relative(workspaceRoot, folder)) || '.';
    return CommandLine.display(['swift', 'build', '--package-path', target, '--configuration', 'release', '--scratch-path', join(target, 'dist'), '--force-resolved-versions', '--disable-index-store']);
};

const resolveBinary = Effect.fnUntraced(function* (workspaceRoot?: string) {
    const binary = yield* Effect.try({
        try: () => fileURLToPath(import.meta.resolve('#/analyzer/binary')),
        catch: () => new Cause.NoSuchElementError('nx-swift-analyzer absent'),
    });
    const fs = yield* FileSystem.FileSystem;
    yield* fs.access(binary).pipe(Effect.catchReason('PlatformError', 'NotFound', () => new Cause.NoSuchElementError(`nx-swift-analyzer absent, ${rebuildHint(binary, workspaceRoot)} builds it`)));
    return binary;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const analyzer = Object.assign(resolveBinary, { root: analyzerRoot, rebuildHint });

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyzer };
