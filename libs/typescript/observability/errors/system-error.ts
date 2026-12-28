import { PlatformError, Predicate, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const TAGS = new Map<unknown, PlatformError.SystemErrorTag>(
    Record.toEntries({
        AlreadyExists: ['EEXIST'],
        BadResource: ['EBADF', 'EINVAL', 'EISDIR', 'ELOOP', 'ENAMETOOLONG', 'ENOTDIR', 'ENOTSOCK'],
        Busy: ['EBUSY', 'ETXTBSY'],
        DirectoryNotEmpty: ['ENOTEMPTY'],
        InvalidData: ['EBADMSG', 'EILSEQ'],
        NotFound: ['ENOENT', 'ERR_MODULE_NOT_FOUND', 'ESRCH', 'MODULE_NOT_FOUND'],
        PermissionDenied: ['EACCES', 'EPERM'],
        TimedOut: ['ETIMEDOUT'],
        WouldBlock: ['EAGAIN', 'EWOULDBLOCK'],
    }).flatMap(([tag, codes]) => codes.map((code) => [code, tag] as const)),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const systemError =
    ({ code, ...details }: Omit<Parameters<typeof PlatformError.systemError>[0], '_tag' | 'cause'> & { readonly code?: string | undefined }) =>
    (cause?: unknown) =>
        PlatformError.systemError({ ...details, ...(cause !== undefined && { cause }), _tag: reason(cause) ?? (Predicate.hasProperty(cause, 'info') ? reason(cause.info) : undefined) ?? TAGS.get(code) ?? 'Unknown' });

const reason = (error: unknown) => (Predicate.hasProperty(error, 'code') ? TAGS.get(error.code) : undefined);

// --- [EXPORTS] -------------------------------------------------------------------------

export { systemError };
