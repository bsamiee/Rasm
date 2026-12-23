import { runInNewContext } from 'node:vm';
import { parse } from 'acorn';
import { Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LATER_GLOBALS = ['Promise', 'Proxy', 'Reflect', 'Symbol', 'Map', 'Set', 'WeakMap', 'WeakSet', 'BigInt', 'Atomics', 'SharedArrayBuffer'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runEcmaScript = (source: string, ecmaVersion: 3 | 5, host: object = {}): unknown => {
    parse(source, { ecmaVersion, allowReserved: ecmaVersion === 3 && 'never' });
    return runInNewContext(source, { ...host, ...Record.fromIterableWith(LATER_GLOBALS, (name) => [name, undefined]) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runEcmaScript };
