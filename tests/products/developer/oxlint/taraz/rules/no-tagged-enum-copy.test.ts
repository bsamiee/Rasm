import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-tagged-enum-copy', {
    valid: [
        { name: 'allows destructuring named cases and spreading an instantiated variant value', code: `import { Data } from 'effect'; const { Open, Closed, $match } = Data.taggedEnum<State>(); const copy = { ...Open({}) };` },
        {
            name: 'allows reading named cases, empty Object.assign targets, and shadowed Object or binding',
            code: `import { taggedEnum } from 'effect/Data'; const cases = taggedEnum(); const named = { Start: cases.Start }; Object.assign(cases); Object.assign(cases, {}, null, undefined); function read(Object) { return Object.keys(cases); } function use(cases) { return { ...cases }; }`,
        },
        { name: 'allows spreading a reassigned let variable or calling Object.defineProperty on another object', code: `import { Data } from 'effect'; const cases = Data.taggedEnum(); let source = cases; source = { Open }; const copy = { ...source }; Object.defineProperty(other, 'handle', { value: handler });` },
    ],
    invalid: [
        { name: 'reports spreading a taggedEnum result directly into an object literal', code: `import { Data } from 'effect';\nconst copy = { ...Data.taggedEnum<State>() };`, errors: [{ messageId: 'copy', line: 2 }] },
        {
            name: 'reports rest destructuring in declaration or assignment from an aliased taggedEnum',
            code: `import { taggedEnum as make } from 'effect/Data';\nconst cases = make<State>();\nconst names = cases;\nconst { Open, ...others } = names;\n({ ...rest } = cases);`,
            errors: [
                { messageId: 'copy', line: 4 },
                { messageId: 'copy', line: 5 },
            ],
        },
        {
            name: 'reports enumerating taggedEnum keys via Object.keys, globalThis.Object.entries, or Reflect.ownKeys',
            code: `import * as E from 'effect';\nlet cases = E.Data.taggedEnum<State>();\nObject.keys(cases);\nglobalThis.Object['entries'](cases);\nReflect.ownKeys(cases);`,
            errors: [
                { messageId: 'copy', line: 3 },
                { messageId: 'copy', line: 4 },
                { messageId: 'copy', line: 5 },
            ],
        },
        {
            name: 'reports Object.assign copying from a taggedEnum as copy and writing onto it as overwrite',
            code: `import * as Data from 'effect/Data';\nconst cases = Data.taggedEnum<State>();\nObject.assign({}, cases);\nObject.assign(cases, helpers);`,
            errors: [
                { messageId: 'copy', line: 3 },
                { messageId: 'overwrite', line: 4 },
            ],
        },
        {
            name: 'reports attaching properties to a taggedEnum via member assignment, Object.defineProperty, or Reflect.defineProperty',
            code: `import { Data } from 'effect';\nconst extended = Data.taggedEnum<State>() as Handlers;\nextended.handle = handler;\nconst cases = Data.taggedEnum<State>();\nObject.defineProperty(cases, 'handle', { value: handler });\nReflect.defineProperty(cases, 'handle', { value: handler });`,
            errors: [
                { messageId: 'overwrite', line: 3 },
                { messageId: 'overwrite', line: 5 },
                { messageId: 'overwrite', line: 6 },
            ],
        },
    ],
});
