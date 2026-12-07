import { paths } from '@rasm/nx/paths';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ancestorDirectories = (root: string): readonly string[] => {
    const normalized = paths.normalizeRoot(root);
    return normalized === '.' ? ['.'] : [normalized, ...paths.ancestors(normalized)];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ancestorDirectories };
