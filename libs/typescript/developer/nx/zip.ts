import { ZipFile } from 'node:zlib';
import { Cause, Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeMember = (entry: string): string => entry.replaceAll('\\', '/').replace(/^(?:\.\/|\/)+/u, '');

const matchesMember = (entryPath: string, member: string): boolean => {
    const normalized = normalizeMember(entryPath);
    const target = normalizeMember(member);
    return normalized === target || (normalized.endsWith(`/${target}`) && !normalized.slice(0, -target.length - 1).includes('/'));
};

const readZipEntry = Effect.fnUntraced(function* (archivePath: string, member: string) {
    const unreadable = (cause: unknown) => new Cause.UnknownError(cause, `${archivePath} does not read as a zip archive`);
    const archive = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => ZipFile.open(archivePath), catch: unreadable }));
    const matched = yield* Effect.fromNullishOr(archive.keys().find((entryPath) => matchesMember(entryPath, member))).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${archivePath} holds no ${member}`)));
    const entry = yield* Effect.try({ try: () => archive.getSync(matched), catch: unreadable });
    return yield* Effect.tryPromise({ try: () => entry.content(), catch: unreadable });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { readZipEntry };
