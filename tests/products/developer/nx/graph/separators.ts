import path from 'node:path/posix';
import { Predicate, Record, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const windows = {
    ...path,
    ...Struct.pick(path.win32, ['dirname', 'basename', 'extname', 'isAbsolute', 'parse', 'matchesGlob']),
    ...Record.map(Struct.pick(path, ['join', 'resolve', 'normalize', 'relative']), (operation: (...paths: string[]) => string) => (...paths: string[]) => {
        const result = operation(...paths.map((segment) => segment.replaceAll('\\', '/')));
        return path.isAbsolute(result) ? result : result.replaceAll('/', '\\');
    }),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Separators = {
    windows: false,
    path: Record.map({ ...path }, (member, name) => {
        const other = windows[name];
        return Predicate.isFunction(member) && Predicate.isFunction(other) ? new Proxy(member, { apply: (target, receiver, args): unknown => Reflect.apply(Separators.windows ? other : target, receiver, args) }) : member;
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Separators };
