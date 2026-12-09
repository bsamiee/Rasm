import type { constants } from 'node:os';
import { Array, type Cause, Option, PlatformError, Predicate, pipe, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAGS: Record.ReadonlyRecord<string, PlatformError.SystemErrorTag> = {
    ENOENT: 'NotFound',
    ESRCH: 'NotFound',
    EACCES: 'PermissionDenied',
    EPERM: 'PermissionDenied',
    EEXIST: 'AlreadyExists',
    EBADF: 'BadResource',
    EISDIR: 'BadResource',
    ENOTDIR: 'BadResource',
    ELOOP: 'BadResource',
    ENAMETOOLONG: 'BadResource',
    ENOTSOCK: 'BadResource',
    EBUSY: 'Busy',
    ETXTBSY: 'Busy',
    ENOTEMPTY: 'DirectoryNotEmpty',
    EBADMSG: 'InvalidData',
    EILSEQ: 'InvalidData',
    ETIMEDOUT: 'TimedOut',
    EAGAIN: 'WouldBlock',
    EWOULDBLOCK: 'WouldBlock',
} satisfies Partial<Record.ReadonlyRecord<keyof typeof constants.errno, PlatformError.SystemErrorTag>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const systemError = ({ code, ...options }: Omit<PlatformError.SystemError, keyof Cause.YieldableError | '_tag'> & { readonly cause?: unknown; readonly code?: string | undefined }): PlatformError.PlatformError =>
    PlatformError.systemError({
        ...options,
        _tag: pipe(
            [Predicate.hasProperty(options.cause, 'code') && options.cause.code, code],
            Array.filter(Predicate.isString),
            Array.findFirst((key) => Record.get(TAGS, key)),
            Option.getOrElse(() => 'Unknown' as const),
        ),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { systemError };
