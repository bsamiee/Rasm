import { join, posix } from 'node:path';
import { paths } from '@rasm/nx/paths';
import { Array, Cause, Effect, FileSystem, Glob, Schema } from 'effect';
import { Toml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

interface OwnedWorkspace {
    readonly root: string;
    readonly lock: string;
    readonly manifest: string;
}

interface WorkspaceDiscovery {
    readonly workspaceRoot: string;
    readonly multiGlob: (globs: readonly string[], exclude?: readonly string[]) => Promise<readonly (readonly string[])[]>;
    readonly isContained: (relativePath: string) => boolean;
    readonly ancestors: (at: string) => readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCK_FILE = 'uv.lock';
const PYPROJECT = 'pyproject.toml';

// --- [MODELS] --------------------------------------------------------------------------

const WorkspaceManifest = Schema.Struct({
    tool: Schema.Struct({ uv: Schema.Struct({ workspace: Schema.Struct({ members: Schema.Array(Schema.String).pipe(Schema.optionalKey), exclude: Schema.Array(Schema.String).pipe(Schema.optionalKey) }).pipe(Schema.optionalKey) }).pipe(Schema.optionalKey) }).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const depthOf = (root: string): number => (root === '.' ? 0 : root.split('/').length);

const hasGlobChars = (pattern: string): boolean => /[*?[\]{}]/u.test(pattern);

const matchesAnyGlob = (patterns: readonly Glob.Glob[], dir: string): boolean => patterns.some((matcher) => Glob.match(matcher, dir));

const toWorkspacePattern = (workspaceDir: string, pattern: string): string => {
    const joined = paths.normalizeRoot(posix.join(workspaceDir, pattern));
    return joined === '.' ? PYPROJECT : posix.join(joined, PYPROJECT);
};

const resolveFoundWorkspaces = Effect.fnUntraced(function* (foundLocks: readonly string[], { workspaceRoot, multiGlob, isContained, ancestors }: WorkspaceDiscovery) {
    const fs = yield* FileSystem.FileSystem;
    const workspaces = foundLocks.map((lock): OwnedWorkspace => {
        const root = paths.normalizeRoot(posix.dirname(lock));
        return { root, lock, manifest: root === '.' ? PYPROJECT : posix.join(root, PYPROJECT) };
    });
    const parsed = yield* Effect.forEach(
        workspaces,
        (workspace) =>
            fs.readFileString(join(workspaceRoot, workspace.manifest)).pipe(
                Effect.flatMap((text) => Effect.fromResult(Toml.parse(text))),
                Effect.flatMap(Schema.decodeUnknownEffect(WorkspaceManifest)),
                Effect.map((decoded) => ({
                    workspace,
                    members: decoded.tool?.uv?.workspace?.members ?? [],
                    exclude: decoded.tool?.uv?.workspace?.exclude ?? [],
                })),
                Effect.orElseSucceed(() => ({ workspace, members: Array.empty<string>(), exclude: Array.empty<string>() })),
            ),
        { concurrency: 'unbounded' },
    );
    const globMembers = Array.dedupe(parsed.flatMap(({ workspace, members }) => members.filter(hasGlobChars).map((pattern) => toWorkspacePattern(workspace.root, pattern))));
    const globbed =
        globMembers.length === 0
            ? []
            : yield* Effect.tryPromise({
                  try: () => multiGlob(globMembers),
                  catch: (cause) => new Cause.UnknownError(cause, 'Failed to glob uv workspace members'),
              });
    const matchedByPattern = new Map(Iterator.zip([globMembers, globbed]).map(([pattern, files]) => [pattern, files.map((file) => paths.normalizeRoot(posix.dirname(file)))] as const));
    const memberOwner = new Map<string, OwnedWorkspace>();
    const resolveMemberEntry = (workspaceRootDir: string, entry: string) => {
        const candidate = paths.normalizeRoot(posix.join(workspaceRootDir, entry));
        const direct = isContained(candidate) ? [candidate] : [];
        return hasGlobChars(entry) ? (matchedByPattern.get(toWorkspacePattern(workspaceRootDir, entry)) ?? []) : direct;
    };
    parsed
        .toSorted((left, right) => depthOf(left.workspace.root) - depthOf(right.workspace.root) || left.workspace.root.localeCompare(right.workspace.root))
        .forEach(({ workspace, members, exclude }) => {
            const exclusions = exclude.map((pattern) => Glob.make(paths.normalizeRoot(posix.join(workspace.root, pattern))));
            members
                .flatMap((entry) => resolveMemberEntry(workspace.root, entry))
                .filter((dir) => !matchesAnyGlob(exclusions, dir))
                .forEach((dir) => {
                    memberOwner.set(dir, workspace);
                });
        });
    const byLockRoot = new Map(workspaces.map((workspace) => [workspace.root, workspace] as const));
    return {
        lockRoots: workspaces.map(({ root }) => root).toSorted(),
        ownerOf: (directory: string): OwnedWorkspace | undefined => {
            const normalized = paths.normalizeRoot(directory);
            return memberOwner.get(normalized) ?? [normalized, ...ancestors(normalized)].map((dir) => byLockRoot.get(dir)).find((found) => found !== undefined);
        },
    };
});

interface resolveWorkspaces {
    readonly lockRoots: readonly string[];
    readonly ownerOf: (directory: string) => OwnedWorkspace | undefined;
}

const resolveWorkspaces = Effect.fnUntraced(function* (discovery: WorkspaceDiscovery) {
    const [locks = []] = yield* Effect.tryPromise({
        try: () => discovery.multiGlob([`**/${LOCK_FILE}`]),
        catch: (cause) => new Cause.UnknownError(cause, `Failed to glob ${LOCK_FILE} files`),
    });
    return locks.length === 0 ? { lockRoots: Array.empty<string>(), ownerOf: (): OwnedWorkspace | undefined => undefined } : yield* resolveFoundWorkspaces(locks, discovery);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolveWorkspaces };
