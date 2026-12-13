import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/require-typed-property';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { registeredProperties: ['--js-prop', '/^--anim-/'] }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { registeredProperties: [1] }] }, { config: [true, { registeredProperties: ['/[unclosed/'] }] }, { config: [true, { extra: true }] }],
});

testRule({
    description: 'requires typed @property and computationally independent initial-value',
    config: [true, { registeredProperties: ['--js-registered'] }],
    accept: [
        { description: 'typed @property with px initial-value used in style range', code: '@property --tier { syntax: "<integer>"; inherits: false; initial-value: 0; } .a { opacity: if(style(--tier > 0): 1; else: 0); }' },
        { description: 'typed @property with comment in prelude', code: '@property --tier /* comment */ { syntax: "<integer>"; inherits: false; initial-value: 0; } .a { opacity: if(style(--tier > 0): 1; else: 0); }' },
        { description: 'exact equality style() works without @property', code: '.a { opacity: if(style(--open: 1): 1; else: 0); }' },
        { description: 'allow-discrete transition skipped', code: '.a { transition: --state 200ms allow-discrete; }' },
        { description: 'var() used for duration is not a transitioned property', code: '.a { transition: opacity var(--dur); }' },
        { description: 'externally registered property', code: '.a { transition: --js-registered 200ms; }' },
        { description: 'percentage initial-value allowed for <percentage>', code: '@property --ratio { syntax: "<percentage>"; inherits: false; initial-value: 50%; }' },
        { description: 'var() initial-value and its fallback belong to projectwallace/no-invalid-property-registration', code: '@property --gap { syntax: "<length>"; inherits: false; initial-value: var(--space, 1em); }' },
    ],
    reject: [
        {
            description: 'computationally dependent viewport unit in @property initial-value',
            code: '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: 100dvb; }',
            message: `Invalid @property "--hero-h" initial-value "100dvb": must be computationally independent (${RULE_NAME})`,
            line: 1,
            column: 74,
            endLine: 1,
            endColumn: 80,
        },
        {
            description: 'custom ident syntax "percentage" does not permit percentage initial-value',
            code: '@property --mode { syntax: "percentage"; inherits: false; initial-value: 50%; }',
            message: `Invalid @property "--mode" initial-value "50%": must be computationally independent (${RULE_NAME})`,
            line: 1,
            column: 74,
            endLine: 1,
            endColumn: 77,
        },
        {
            description: 'unregistered property in style() range query (case-insensitive STYLE)',
            code: '.a { opacity: if(STYLE(--tier > 0): 1; else: 0); }',
            message: `Custom property "--tier" used in style() range query requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 24,
            endLine: 1,
            endColumn: 30,
        },
        {
            description: 'untyped syntax "*" in @container style() range query',
            code: '@property --cols { syntax: "*"; inherits: false; } @container style(--cols >= 3) { .a { display: grid; } }',
            message: `Custom property "--cols" used in @container style() range query requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 69,
            endLine: 1,
            endColumn: 75,
        },
        {
            description: 'unregistered property in transition ignores commented allow-discrete',
            code: '.a { transition: --progress 200ms; transition-behavior: normal /* allow-discrete */; }',
            message: `Custom property "--progress" used in transition requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 18,
            endLine: 1,
            endColumn: 28,
        },
        {
            description: 'unregistered numeric property animated in @keyframes',
            code: '@keyframes spin { 0% { --angle: 0deg; } 100% { --angle: 360deg; } }',
            message: `Custom property "--angle" used in @keyframes requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 24,
            endLine: 1,
            endColumn: 31,
        },
        {
            description: 'unregistered numeric property animated in vendor-prefixed @-webkit-keyframes',
            code: '@-webkit-keyframes spin { 0% { --angle: 0deg; } 100% { --angle: 360deg; } }',
            message: `Custom property "--angle" used in @keyframes requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 32,
            endLine: 1,
            endColumn: 39,
        },
    ],
});
