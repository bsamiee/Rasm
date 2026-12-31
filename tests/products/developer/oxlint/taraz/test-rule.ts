import { ok } from 'node:assert/strict';
import plugin from 'oxlint-plugin-taraz';
import { RuleTester } from 'oxlint/plugins-dev';
import { describe, it } from 'vitest';
import { Sample } from '#/sample';

// --- [OPERATIONS] ----------------------------------------------------------------------

const testRule = (name: string, cases: RuleTester.TestCases, { everywhere = false }: { readonly everywhere?: boolean } = {}): void => {
    const rule = plugin.rules[name];
    ok(rule !== undefined, `Rule ${name} is not registered`);
    tester.run(name, rule, cases);
    const foreign = everywhere ? [] : Sample.read(name, cases).flatMap(Sample.foreign);
    if (foreign.length > 0) {
        tester.run(`${name} over names of other modules`, rule, { valid: foreign.map(({ test }) => test), invalid: [] });
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

RuleTester.describe = (name, cases) => {
    describe(name, cases);
};

RuleTester.it = it;

const tester = new RuleTester({ languageOptions: { sourceType: 'module', env: { builtin: true }, parserOptions: { lang: 'ts' } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { testRule };
