import { ok } from 'node:assert/strict';
import plugin from 'oxlint-plugin-taraz';
import { RuleTester } from 'oxlint/plugins-dev';
import { describe, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const testRule = (name: string, cases: RuleTester.TestCases): void => {
    const rule = plugin.rules[name];
    ok(rule !== undefined, `Rule ${name} is not registered`);
    tester.run(name, rule, cases);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

RuleTester.describe = (name, cases) => {
    describe(name, cases);
};
RuleTester.it = it;

const tester = new RuleTester({ languageOptions: { sourceType: 'module', parserOptions: { lang: 'ts' } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { testRule };
