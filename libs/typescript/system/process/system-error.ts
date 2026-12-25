import { Array, type Cause, Option, PlatformError, Predicate, pipe, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const TAGS: Record.ReadonlyRecord<string, PlatformError.SystemErrorTag> = {
    ENOENT: 'NotFound',
    ESRCH: 'NotFound',
    ERR_MODULE_NOT_FOUND: 'NotFound',
    MODULE_NOT_FOUND: 'NotFound',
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
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const systemError =
    ({ code, ...details }: Omit<PlatformError.SystemError, keyof Cause.YieldableError | '_tag'> & { readonly code?: string | undefined }) =>
    (cause?: unknown): PlatformError.PlatformError =>
        PlatformError.systemError({
            ...details,
            ...(cause !== undefined && { cause }),
            _tag: pipe(
                [Predicate.hasProperty(cause, 'code') && cause.code, code],
                Array.filter(Predicate.isString),
                Array.findFirst((key) => Record.get(TAGS, key)),
                Option.getOrElse(() => 'Unknown' as const),
            ),
        });

// --- [EXPORTS] -------------------------------------------------------------------------

export { systemError };
