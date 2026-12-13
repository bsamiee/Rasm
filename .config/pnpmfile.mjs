import { join, relative, sep } from 'node:path';
import root from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE = join(import.meta.dirname, '..');
const SOURCE = /^\.\/(?<path>.+)(?<!\.d)\.ts$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

/** @type {(key: string, value: unknown) => unknown} */
const built = (_key, value) => (typeof value === 'string' ? value.replace(SOURCE, './dist/$<path>.js') : value);

/** @type {(target: unknown) => unknown} */
const dist = (target) => (target === undefined ? target : JSON.parse(JSON.stringify(target), built));

// --- [COMPOSITION] ---------------------------------------------------------------------

const hooks = {
    /** @type {(pkg: Readonly<{ exports?: unknown; imports?: unknown }>, dir: string) => object} */
    beforePacking: (pkg, dir) => ({
        ...pkg,
        exports: dist(pkg.exports),
        imports: dist(pkg.imports),
        license: root.license,
        repository: { ...root.repository, directory: relative(WORKSPACE, dir).replaceAll(sep, '/') },
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { hooks };
