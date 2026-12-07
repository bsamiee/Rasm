import { paths } from '@rasm/nx/paths';
import { Formatter, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ENCODE_JSON = Schema.encodeUnknownResult(Schema.fromJsonString(Schema.Unknown));

const formatJson = (value: unknown): string => Result.getOrElse(ENCODE_JSON(value), () => Formatter.format(value));

const ancestorDirectories = (root: string): readonly string[] => {
    const normalized = paths.normalizeRoot(root);
    return normalized === '.' ? ['.'] : [normalized, ...paths.ancestors(normalized)];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Support = {
    ancestorDirectories,
    formatJson,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Support };
