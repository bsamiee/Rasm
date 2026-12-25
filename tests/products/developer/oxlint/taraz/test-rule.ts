import { ok } from 'node:assert/strict';
import plugin from 'oxlint-plugin-taraz';
import { RuleTester } from 'oxlint/plugins-dev';
import { describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const EFFECT = /(?<=\bfrom (?<quote>["']))@?effect(?=["'\/])/gv;
const IMPORTS = /\bimport (?:type )?(?:\* as )?\{? ?(?<names>[^"'\}]*?) ?\}? from\b/gv;
const GLOBALS = /(?<![\w"'.])(?:Error|Infinity|Math|Object|Readonly|Reflect|RegExp|URL|WebSocket|Worker|fetch|globalThis|process|window)(?![\w"':])/gv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const testRule = (name: string, cases: RuleTester.TestCases, { everywhere = false }: { readonly everywhere?: boolean } = {}): void => {
    const rule = plugin.rules[name];
    ok(rule !== undefined, `Rule ${name} is not registered`);
    tester.run(name, rule, cases);
    const foreign = cases.invalid.flatMap(({ name: title = '', code, errors, ...sample }) => {
        const imported = new Set(code.matchAll(IMPORTS).flatMap(({ groups }) => (groups?.['names'] ?? '').split(/[\s,]+/v)));
        const globals = new Set(code.match(GLOBALS)).difference(imported);
        const variants = [
            { title: `${title}, from another package`, code: code.replaceAll(EFFECT, 'other') },
            { title: `${title}, over names the module binds`, code: `import { ${[...globals].join(', ')} } from 'host'; ${code}` },
        ];
        return (Array.isArray(errors) && errors.length > 1) || everywhere
            ? []
            : variants.filter((variant, position) => (position === 0 ? variant.code !== code : globals.size > 0)).map((variant) => ({ ...('options' in sample && { options: sample.options }), ...('filename' in sample && { filename: sample.filename }), name: variant.title, code: variant.code }));
    });
    if (foreign.length > 0) {
        tester.run(`${name} over names of other modules`, rule, { valid: foreign, invalid: [] });
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

RuleTester.describe = (name, cases) => {
    describe(name, cases);
};
RuleTester.it = it;

const tester = new RuleTester({ languageOptions: { sourceType: 'module', parserOptions: { lang: 'ts' } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { testRule };
