import type { constants } from 'node:os';
import { Option, type PlatformError, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAGS: Record.ReadonlyRecord<string, PlatformError.SystemErrorTag> = {
    ENOENT: 'NotFound',
    ESRCH: 'NotFound',
    EACCES: 'PermissionDenied',
    EPERM: 'PermissionDenied',
    EEXIST: 'AlreadyExists',
    EISDIR: 'BadResource',
    ENOTDIR: 'BadResource',
    ELOOP: 'BadResource',
    EBUSY: 'Busy',
    ENOTEMPTY: 'DirectoryNotEmpty',
    ETIMEDOUT: 'TimedOut',
    EAGAIN: 'WouldBlock',
} satisfies { readonly [Name in keyof typeof constants.errno]?: PlatformError.SystemErrorTag };

// --- [OPERATIONS] ----------------------------------------------------------------------

const systemErrorTag = (errno: string): PlatformError.SystemErrorTag => Option.getOrElse(Record.get(TAGS, errno), () => 'Unknown');

// --- [EXPORTS] -------------------------------------------------------------------------

export { systemErrorTag };
