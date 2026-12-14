import { ZipFile } from 'node:zlib';
import { Effect, Schema } from 'effect';
import { ExtensionError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const decodeManifest = Schema.decodeEffect(Manifest.Json);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readManifest = Effect.fnUntraced(function* (archive: string) {
    const subject = `${archive}/${Manifest.file}`;
    const zip = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => ZipFile.open(archive), catch: ExtensionError.from({ _tag: 'Unreadable' }, archive) }));
    yield* zip.has(Manifest.file) ? Effect.void : Effect.fail(ExtensionError.of({ _tag: 'Missing', expected: Manifest.file }, archive));
    const entry = yield* Effect.tryPromise({ try: () => zip.get(Manifest.file), catch: ExtensionError.from({ _tag: 'Unreadable' }, subject) });
    const bytes = yield* Effect.tryPromise({ try: () => entry.content(), catch: ExtensionError.from({ _tag: 'Unreadable' }, subject) });
    return yield* decodeManifest(new TextDecoder().decode(bytes)).pipe(Effect.mapError(ExtensionError.from({ _tag: 'Undecodable' }, subject)));
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { readManifest };
