import { runInNewContext } from 'node:vm';
import { Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ES6_GLOBALS = ['Promise', 'Proxy', 'Reflect', 'Symbol', 'Map', 'Set', 'WeakMap', 'WeakSet', 'BigInt', 'Atomics', 'SharedArrayBuffer'] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const runEs5 = (source: string, host: object = {}): unknown => runInNewContext(source, { ...host, ...Record.fromIterableWith(ES6_GLOBALS, (name) => [name, undefined]) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { runEs5 };
