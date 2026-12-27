import { rm } from 'node:fs/promises';
import { basename, extname } from 'node:path';
import { cloneFile } from '@rasm/process/clone-file.node';
import { Effect, String } from 'effect';
import { HostingError } from '#/errors';
import { ReservedNames } from '#/reserved-names';

// --- [OPERATIONS] ----------------------------------------------------------------------

const stageAssets = (source: string, destination: string) => {
    const unavailable = HostingError.from({ _tag: 'Unavailable' }, destination);
    const filter = (file: string) => String.toLowerCase(extname(file)) !== '.map' && basename(file) !== ReservedNames.workerAssets.headers;
    return Effect.tryPromise({ try: () => rm(destination, { recursive: true, force: true }), catch: unavailable }).pipe(Effect.andThen(cloneFile(source, destination, { recursive: true, filter }).pipe(Effect.mapError(unavailable))), Effect.as(destination));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { stageAssets };
