import { readFileSync } from 'node:fs';
import { join, relative, sep } from 'node:path';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE = join(import.meta.dirname, '..');
const SOURCE = /^\.\/(?<path>.+)(?<!\.d)\.ts$/;
const { license, repository } = JSON.parse(readFileSync(join(WORKSPACE, 'package.json'), 'utf8'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const dist = (target) =>
    typeof target === 'string'
        ? target.replace(SOURCE, './dist/$<path>.js')
        : Array.isArray(target)
          ? target.map(dist)
          : typeof target === 'object' && target !== null
            ? Object.fromEntries(Object.entries(target).map(([condition, value]) => [condition, dist(value)]))
            : target;

// --- [COMPOSITION] ---------------------------------------------------------------------

const hooks = {
    beforePacking: (pkg, dir) => ({
        ...pkg,
        exports: dist(pkg.exports),
        imports: dist(pkg.imports),
        license,
        repository: { ...repository, directory: relative(WORKSPACE, dir).replaceAll(sep, '/') },
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { hooks };
