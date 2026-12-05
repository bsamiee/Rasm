import type { constants } from 'node:os';
import type { PlatformError, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAGS: ReadonlyMap<string, PlatformError.SystemErrorTag> = new Map(
    Object.entries({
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
    } satisfies Partial<Record.ReadonlyRecord<keyof typeof constants.errno, PlatformError.SystemErrorTag>>),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const classifyErrno = (code: string | undefined): PlatformError.SystemErrorTag => (code === undefined ? undefined : TAGS.get(code)) ?? 'Unknown';

// --- [EXPORTS] -------------------------------------------------------------------------

export { classifyErrno };
