import { dirname, relative, sep } from 'node:path';
import root from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE = dirname(import.meta.dirname);
const SOURCE = /^\.\/(?<path>.+)(?<!\.d)\.(?:(?<module>[cm])ts|tsx?)$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

/** @type {(target: unknown) => unknown} */
const dist = (target) =>
    target === undefined
        ? target
        : JSON.parse(
              JSON.stringify(target),
              /** @param {unknown} value */
              (_key, value) => (typeof value === 'string' ? value.replace(SOURCE, './dist/$<path>.$<module>js') : value),
          );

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
