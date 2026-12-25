import { Option, Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const fakeRequire =
    (modules: Record.ReadonlyRecord<string, unknown>) =>
    (id: string): unknown =>
        Record.get(modules, id).pipe(Option.getOrThrowWith(() => new Error(`Cannot find module '${id}'`)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { fakeRequire };
