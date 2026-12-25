import type { RuleTester } from 'oxlint/plugins-dev';

// --- [VALUES] --------------------------------------------------------------------------

const PACKAGES = /(?<=\bfrom (?<quote>["']))(?:@?effect(?=["'\/])|node:)/gv;
const IMPORTS = /\bimport (?:type )?(?:\* as )?\{? ?(?<names>[^"'\}]*?) ?\}? from\b/gv;
const DECLARED = /\b(?:class|const|function\*?|interface|let|type|var) (?<name>[\w$]+)/gv;
const NAMES = /(?<![\w"'.])[A-Za-z]\w*(?![\w"':])/gv;
const GLOBALS = new Set([
    ...Object.getOwnPropertyNames(globalThis).filter((name) => /^(?!Promise$)[A-Z]/v.test(name)),
    'Readonly',
    'ReadonlyArray',
    'ReadonlyMap',
    'ReadonlySet',
    'Worker',
    'console',
    'devicePixelRatio',
    'document',
    'fetch',
    'globalThis',
    'indexedDB',
    'innerWidth',
    'matchMedia',
    'process',
    'screen',
    'scrollY',
    'self',
    'setTimeout',
    'window',
]);

// --- [TYPES] ---------------------------------------------------------------------------

type Sample = { readonly rule: string; readonly reports: number; readonly test: Omit<RuleTester.ValidTestCase, 'after' | 'before'> & { readonly name: string } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const Sample = {
    read: (rule: string, cases: RuleTester.TestCases): readonly Sample[] => [
        ...cases.valid.map((given): Sample => {
            const test = typeof given === 'string' ? { code: given } : given;
            return { rule, reports: 0, test: { ...test, name: test.name ?? test.code } };
        }),
        ...cases.invalid.map(({ errors, output: _output, ...test }): Sample => ({ rule, reports: typeof errors === 'number' ? errors : errors.length, test: { ...test, name: test.name ?? test.code } })),
    ],
    foreign: ({ rule, reports, test }: Sample): readonly Sample[] => {
        const { name, code } = test;
        const bound = new Set([...code.matchAll(IMPORTS).flatMap(({ groups }) => (groups?.['names'] ?? '').split(/[\s,]+/v)), ...code.matchAll(DECLARED).map(({ groups }) => groups?.['name'] ?? '')]);
        const globals = new Set(code.match(NAMES)).intersection(GLOBALS).difference(bound);
        const variants = [
            { name: `${name}, from another package`, code: code.replaceAll(PACKAGES, 'other/') },
            { name: `${name}, over names the module binds`, code: globals.size > 0 ? `import { ${[...globals].join(', ')} } from 'host'; ${code}` : code },
        ];
        return variants.filter((variant) => reports === 1 && variant.code !== code).map((variant) => ({ rule, reports: 0, test: { ...test, ...variant } }));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sample };
