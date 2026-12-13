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
        { description: 'typed shorthand registration with a compound syntax', code: '@property --tier type(<length> | <percentage>): 0px; .a { transition: --tier 200ms; }' },
        { description: 'exact equality style() works without @property', code: '.a { opacity: if(style(--open: 1): 1; else: 0); }' },
        { description: 'allow-discrete transition skipped', code: '.a { transition: --state 200ms allow-discrete; }' },
        { description: 'important behavior longhand wins over a later shorthand', code: '.a { transition-behavior: allow-discrete !important; transition: --state 200ms; }' },
        { description: 'var() used for duration is not a transitioned property', code: '.a { transition: opacity var(--dur); }' },
        { description: 'externally registered property', code: '.a { transition: --js-registered 200ms; }' },
        { description: 'percentage initial-value allowed for <percentage>', code: '@property --ratio { syntax: "<percentage>"; inherits: false; initial-value: 50%; }' },
        { description: 'viewport units are independent of element styles', code: '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: 100dvb; }' },
        { description: 'viewport calculations are independent of element styles', code: '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: calc(100vh - 10px); }' },
        { description: 'var() initial-value and its fallback belong to projectwallace/no-invalid-property-registration', code: '@property --gap { syntax: "<length>"; inherits: false; initial-value: var(--space, 1em); }' },
    ],
    reject: [
        {
            description: 'checks the behavior for the same transition-property list slot',
            code: '.a { transition-property: --color, --step; transition-behavior: allow-discrete, normal; }',
            message: `Custom property "--step" used in transition-property requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 36,
            endLine: 1,
            endColumn: 42,
        },
        {
            description: 'a later transition shorthand resets an earlier behavior longhand',
            code: '.a { transition-behavior: allow-discrete; transition: --step 200ms; }',
            message: `Custom property "--step" used in transition requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 55,
            endLine: 1,
            endColumn: 61,
        },
        {
            description: 'a later behavior longhand overrides shorthand behavior',
            code: '.a { transition: --step 200ms allow-discrete; transition-behavior: normal; }',
            message: `Custom property "--step" used in transition requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 18,
            endLine: 1,
            endColumn: 24,
        },
        {
            description: 'escaped style query function name',
            code: String.raw`.a { opacity: if(st\79le(--tier > 0): 1; else: 0); }`,
            message: `Custom property "--tier" used in style() range query requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 26,
            endLine: 1,
            endColumn: 32,
        },
        {
            description: 'unregistered transition target with an escaped leading hyphen',
            code: String.raw`.a { transition: \2d-tilt 200ms; }`,
            message: `Custom property "--tilt" used in transition requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 18,
            endLine: 1,
            endColumn: 26,
        },
        {
            description: 'escaped and unescaped declarations target the same keyframe property',
            code: String.raw`@keyframes spin { from { --\61ngle: 0deg; } to { --angle: 360deg; } }`,
            message: `Custom property "--angle" used in @keyframes requires a typed @property registration (syntax !== "*") (${RULE_NAME})`,
            line: 1,
            column: 26,
            endLine: 1,
            endColumn: 35,
        },
        {
            description: 'container unit in @property initial-value depends on element styles',
            code: '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: 100cqb; }',
            message: `Invalid @property "--hero-h" initial-value "100cqb": must be computationally independent (${RULE_NAME})`,
            line: 1,
            column: 74,
            endLine: 1,
            endColumn: 80,
        },
        {
            description: 'a font unit in a shorthand registration has its own source range',
            code: '@property --gap <length>: 1rem;',
            message: `Invalid @property "--gap" initial-value "1rem": must be computationally independent (${RULE_NAME})`,
            line: 1,
            column: 27,
            endLine: 1,
            endColumn: 31,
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
