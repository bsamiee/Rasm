import { ZipFile } from 'node:zlib';
import { Effect } from 'effect';
import { NxError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeMember = (entry: string): string => entry.replaceAll('\\', '/').replace(/^(?:\.\/|\/)+/u, '');

const readZipEntry = Effect.fnUntraced(function* (archivePath: string, member: string) {
    const unreadable = NxError.of({ _tag: 'Failed' }, `zip archive ${archivePath}`);
    const pattern = new RegExp(`^(?:[^/]+/)?${RegExp.escape(normalizeMember(member))}$`, 'u');
    const archive = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => ZipFile.open(archivePath), catch: unreadable }));
    const matched = yield* Effect.fromNullishOr(archive.keys().find((entryPath) => pattern.test(normalizeMember(entryPath)))).pipe(Effect.mapError(NxError.of({ _tag: 'Missing' }, `${member} in ${archivePath}`)));
    return yield* Effect.tryPromise({ try: () => archive.getSync(matched).content(), catch: unreadable });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { readZipEntry };
