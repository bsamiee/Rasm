import type { constants } from 'node:os';
import { Option, type PlatformError, Record } from 'effect';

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

const classifyErrno = (code: string | undefined): PlatformError.SystemErrorTag =>
    Option.fromUndefinedOr(code).pipe(
        Option.flatMap((key) => Record.get(TAGS, key)),
        Option.getOrElse(() => 'Unknown' as const),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { classifyErrno };
