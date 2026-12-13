import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'rasm/require-layer';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { noFragmentedLayers: true }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { noFragmentedLayers: 'yes' }] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'requires top-level rules inside named @layer while ignoring @keyframes stops',
    config: true,
    accept: [
        { description: 'rule inside named @layer', code: '@layer reset, components; @layer components { .card { display: block; } }' },
        { description: 'nested rule inside @layer', code: '@layer components { .card { & .title { color: currentcolor; } } }' },
        { description: '@keyframes stops outside @layer', code: '@keyframes fade { 0% { opacity: 0; } 100% { opacity: 1; } }' },
        { description: 'top-level @property and @font-face', code: '@property --scale { syntax: "<number>"; inherits: false; initial-value: 1; }' },
    ],
    reject: [
        {
            description: 'unlayered top-level rule',
            code: ':host { display: block; }',
            message: `Expected rule ":host" to be nested inside a named @layer (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 26,
        },
        {
            description: 'rule inside anonymous @layer',
            code: '@layer { .card { display: block; } }',
            message: `Expected rule ".card" to be nested inside a named @layer (${RULE_NAME})`,
            line: 1,
            column: 10,
            endLine: 1,
            endColumn: 35,
        },
        {
            description: 'rule inside top-level @media without @layer',
            code: '@media (width >= 40rem) { .card { display: block; } }',
            message: `Expected rule ".card" to be nested inside a named @layer (${RULE_NAME})`,
            line: 1,
            column: 27,
            endLine: 1,
            endColumn: 52,
        },
    ],
});

testRule({
    description: 'derives layer order from @layer statements (including dotted sub-layers) and enforces noFragmentedLayers',
    config: [true, { noFragmentedLayers: true }],
    accept: [
        { description: 'statement declaration plus single block opening', code: '@layer tokens, components.buttons; @layer components.buttons { .a { display: block; } }' },
        { description: 'nested sub-layer under a declared dotted layer', code: '@layer tokens, components.buttons; @layer components.buttons.primary { .btn { display: inline-flex; } }' },
    ],
    reject: [
        {
            description: 'sibling sub-layer missing from the order statement',
            code: '@layer tokens, components.buttons; @layer components.cards { .a { display: block; } }',
            message: `Layer "components.cards" is missing from the @layer order statement, so it lands last and outranks every declared layer; name a declared layer (${RULE_NAME})`,
            line: 1,
            column: 43,
            endLine: 1,
            endColumn: 59,
        },
        {
            description: 'duplicate @layer block reopening',
            code: '@layer components.buttons { .a { display: block; } } @layer components.buttons { .b { display: grid; } }',
            message: `Unexpected duplicate @layer "components.buttons" block in the same stylesheet; consolidate into one block (${RULE_NAME})`,
            line: 1,
            column: 54,
            endLine: 1,
            endColumn: 105,
        },
    ],
});
