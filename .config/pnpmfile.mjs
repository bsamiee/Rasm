import { dirname, relative, sep } from 'node:path';
import root from '#/package.json' with { type: 'json' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const SOURCE = /^\.\/(?<path>.+)(?<!\.d)\.(?:(?<module>[cm])ts|tsx?)$/v;

/** @type {(target: unknown) => unknown} */
const rewriteTargets = (target) =>
    target === undefined
        ? target
        : JSON.parse(
              JSON.stringify(target),
              /** @param {unknown} value */
              (_key, value) => (typeof value === 'string' ? value.replace(SOURCE, './dist/$<path>.$<module>js') : value),
          );

// --- [COMPOSITION] ---------------------------------------------------------------------

const WORKSPACE = dirname(import.meta.dirname);

const hooks = {
    /** @type {(pkg: Readonly<{ exports?: unknown; imports?: unknown }>, dir: string) => object} */
    beforePacking: (pkg, dir) => ({ ...pkg, exports: rewriteTargets(pkg.exports), imports: rewriteTargets(pkg.imports), license: root.license, repository: { ...root.repository, directory: relative(WORKSPACE, dir).replaceAll(sep, '/') } }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { hooks };
