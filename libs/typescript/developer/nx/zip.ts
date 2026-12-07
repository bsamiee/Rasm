import { ZipFile } from 'node:zlib';
import { Cause, Effect, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeMember = (entry: string): string => entry.replaceAll('\\', '/').replace(/^(?:\.\/|\/)+/u, '');

const readZipEntry = Effect.fnUntraced(function* (archivePath: string, member: string) {
    const pattern = new RegExp(`^(?:[^/]+/)?${RegExp.escape(normalizeMember(member))}$`, 'u');
    const archive = yield* Effect.acquireDisposable(Effect.promise(() => ZipFile.open(archivePath)));
    const matched = yield* Effect.fromOption(Option.fromUndefinedOr(archive.keys().find((entryPath) => pattern.test(normalizeMember(entryPath)))), () => new Cause.NoSuchElementError(`${member} in ${archivePath}`));
    return yield* Effect.promise(() => archive.getSync(matched).content());
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { readZipEntry };
