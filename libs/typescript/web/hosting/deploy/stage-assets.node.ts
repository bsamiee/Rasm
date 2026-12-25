import { constants, cp, rm } from 'node:fs/promises';
import { basename, extname } from 'node:path';
import { Effect, String } from 'effect';
import { Reserved } from '#/app/reserved';
import { HostingError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const stageAssets = (source: string, destination: string) =>
    Effect.tryPromise({
        try: () => rm(destination, { recursive: true, force: true }).then(() => cp(source, destination, { recursive: true, mode: constants.COPYFILE_FICLONE, filter: (file) => String.toLowerCase(extname(file)) !== '.map' && basename(file) !== Reserved.workerAssets.headers })),
        catch: HostingError.from({ _tag: 'Unavailable' }, destination),
    }).pipe(Effect.as(destination));

// --- [EXPORTS] -------------------------------------------------------------------------

export { stageAssets };
