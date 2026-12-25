import { readFileSync } from 'node:fs';
import { createContext, runInContext } from 'node:vm';
import { parse } from 'acorn';
import { Predicate, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LATER_THAN_ES5: ReadonlySet<string> = new Set(['Promise', 'Proxy', 'Reflect', 'Symbol', 'Map', 'Set', 'WeakMap', 'WeakSet', 'BigInt', 'Atomics', 'SharedArrayBuffer']);
const DECLARED = [import.meta.resolve('types-for-adobe/shared/JavaScript.d.ts'), import.meta.resolve('types-for-adobe/shared/global.d.ts')].map((url) => readFileSync(new URL(url), 'utf-8').replaceAll('\r', '')).join('\n');
const MEMBERS = Record.fromEntries(
    DECLARED.matchAll(/^interface (?<name>\w+)(?:<\w+>)? \{\n(?<body>.*?)^\}/gmsv).map(
        ({ groups: { name = '', body = '' } = {} }) =>
            [
                name,
                body
                    .matchAll(/^ {2}(?:readonly )?(?<member>\w+)[\(:<?]/gmv)
                    .map(({ groups }) => groups?.['member'] ?? '')
                    .toArray(),
            ] as const,
    ),
);
const GLOBALS: ReadonlySet<string> = new Set([...DECLARED.matchAll(/^declare (?:const|function|var) (?<name>\w+)/gmv).map(({ groups }) => groups?.['name'] ?? ''), 'undefined', 'EvalError', 'RangeError', 'ReferenceError', 'SyntaxError', 'TypeError', 'URIError']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const removeOwn = (held: unknown, isRemoved: (name: string) => boolean) => {
    if (Predicate.isObjectKeyword(held)) {
        Object.getOwnPropertyNames(held)
            .filter(isRemoved)
            .forEach((name) => {
                Reflect.deleteProperty(held, name);
            });
    }
};
const runEcmaScript = (source: string, ecmaVersion: 3 | 5, host: object = {}): unknown => {
    parse(source, { ecmaVersion, allowReserved: ecmaVersion === 3 && 'never' });
    const context = createContext({ ...host });
    removeOwn(runInContext('this', context), (name) => !Object.hasOwn(host, name) && (ecmaVersion === 5 ? LATER_THAN_ES5.has(name) : !GLOBALS.has(name)));
    Record.toEntries(ecmaVersion === 5 ? {} : MEMBERS)
        .filter(([name]) => GLOBALS.has(name) && !Object.hasOwn(host, name))
        .forEach(([name, members]) => {
            const held: unknown = runInContext(`this.${name}`, context);
            const own = new Set(['length', 'name', 'prototype', ...(typeof held === 'function' ? (MEMBERS[`${name}Constructor`] ?? []) : members)]);
            const inherited = new Set(['constructor', 'length', 'name', ...members, ...(MEMBERS['Object'] ?? [])]);
            removeOwn(held, (member) => !own.has(member));
            removeOwn(typeof held === 'function' && name !== 'RegExp' ? held.prototype : undefined, (member) => !inherited.has(member));
        });
    return runInContext(source, context);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runEcmaScript };
