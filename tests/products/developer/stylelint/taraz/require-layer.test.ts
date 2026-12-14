import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/require-layer';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });

testRule({
    description: 'checks layer ordering even when repeated blocks are allowed',
    config: [true, { noFragmentedLayers: false }],
    accept: [{ code: '@layer components; @layer components { .tab { opacity: 1; } } @layer components { .label { overflow: clip; } }' }],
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
    description: 'derives layer order from @layer statements (including dotted sub-layers) and rejects fragmented layers by default',
    config: true,
    accept: [
        { description: 'statement declaration plus single block opening', code: '@layer tokens, components.buttons; @layer components.buttons { .a { display: block; } }' },
        { description: 'nested sub-layer under a declared dotted layer', code: '@layer tokens, components.buttons; @layer components.buttons.primary { .btn { display: inline-flex; } }' },
        { description: 'a layer reopened in disjoint media branches retains its conditions', code: '@layer components; @media screen { @layer components { .a { display: grid; } } } @media print { @layer components { .b { display: block; } } }' },
        { description: 'a conditional order statement does not impose an unconditional order', code: '@media print { @layer paper; } @layer screen { .a { display: grid; } }' },
        { description: 'equivalent escaped names share the same order entry', code: String.raw`@layer tokens, comp\6f nents; @layer components { .a { display: grid; } }` },
    ],
    reject: [
        {
            description: 'a conditional order entry cannot admit an unconditional layer',
            code: '@layer tokens; @media print { @layer paper; } @layer paper { .a { display: grid; } }',
            fixed: '@layer tokens, paper; @media print { @layer paper; } @layer paper { .a { display: grid; } }',
            message: `Layer "paper" is missing from the @layer order statement. Add the layer to the order or use a declared layer (${RULE_NAME})`,
            line: 1,
            column: 54,
            endLine: 1,
            endColumn: 59,
        },
        {
            description: 'sibling sub-layer missing from the order statement',
            code: '@layer tokens, components.buttons; @layer components.cards { .a { display: block; } }',
            fixed: '@layer tokens, components.buttons, components.cards; @layer components.cards { .a { display: block; } }',
            message: `Layer "components.cards" is missing from the @layer order statement. Add the layer to the order or use a declared layer (${RULE_NAME})`,
            line: 1,
            column: 43,
            endLine: 1,
            endColumn: 59,
        },
        {
            description: 'duplicate @layer block reopening',
            code: '@layer components.buttons { .a { display: block; } } @layer components.buttons { .b { display: grid; } }',
            fixed: '@layer components.buttons { .a { display: block; } .b { display: grid; } }',
            message: `Unexpected duplicate @layer "components.buttons" block in the same context. Consolidate into one block (${RULE_NAME})`,
            line: 1,
            column: 54,
            endLine: 1,
            endColumn: 105,
        },
        {
            description: 'an escaped dot in an identifier does not create a sub-layer',
            code: String.raw`@layer theme\.nested, theme.other; @layer theme.nested { .a { display: grid; } }`,
            fixed: String.raw`@layer theme\.nested, theme.other, theme.nested; @layer theme.nested { .a { display: grid; } }`,
            message: `Layer "theme.nested" is missing from the @layer order statement. Add the layer to the order or use a declared layer (${RULE_NAME})`,
            line: 1,
            column: 43,
            endLine: 1,
            endColumn: 55,
        },
        {
            description: 'duplicate blocks within the same media query can be consolidated',
            code: '@media print { @layer paper { .a { display: block; } } @layer paper { .b { display: grid; } } }',
            fixed: '@media print { @layer paper { .a { display: block; } .b { display: grid; } } }',
            message: `Unexpected duplicate @layer "paper" block in the same context. Consolidate into one block (${RULE_NAME})`,
            line: 1,
            column: 56,
            endLine: 1,
            endColumn: 94,
        },
    ],
});
