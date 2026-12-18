import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-reexport', {
    valid: [{ name: 'allows exporting a derived value or default-exporting a named import', code: `import { a } from 'x'; import { config } from 'testing'; const b = a(); export { b }; export default config;` }],
    invalid: [
        { name: 'reports default-exporting an imported namespace via a local alias', code: `import * as upstream from 'upstream';\nconst exported = upstream;\nexport default exported;`, errors: [{ messageId: 'reexport', line: 3 }] },
        {
            name: 'reports destructuring or projecting members directly from an imported namespace into exports',
            code: `import * as upstream from 'upstream';\nexport const { read } = upstream;\nexport const write = upstream.write;`,
            errors: [
                { messageId: 'reexport', line: 2 },
                { messageId: 'reexport', line: 3 },
            ],
        },
        { name: 'reports re-exporting an imported binding through local constant aliases', code: `import { read } from 'upstream';\nconst first = read;\nconst second = first;\nexport { second };`, errors: [{ messageId: 'reexport', line: 4 }] },
        {
            name: 'reports export * and export type * declarations',
            code: `export * from 'domain';\nexport * as protocol from 'wire';\nexport type * from 'types';`,
            errors: [
                { messageId: 'reexport', line: 1 },
                { messageId: 'reexport', line: 2 },
                { messageId: 'reexport', line: 3 },
            ],
        },
        {
            name: 'reports named re-exports from a specifier or local import binding',
            code: `import { a } from 'x';\nexport { a };\nexport { b } from 'y';\nexport { default } from 'http';`,
            errors: [
                { messageId: 'reexport', line: 2 },
                { messageId: 'reexport', line: 3 },
                { messageId: 'reexport', line: 4 },
            ],
        },
    ],
});
