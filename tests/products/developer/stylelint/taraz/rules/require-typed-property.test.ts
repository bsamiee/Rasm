import { testRule } from '#/rule-tester';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('require-typed-property', {
    setting: [true, { registeredProperties: ['--js-registered'] }],
    accept: {
        'typed @property with a comment in the prelude': '@property --tier /* comment */ { syntax: "<integer>"; initial-value: 0; } .a { transition: --tier 200ms; }',
        'typed shorthand registration with a compound syntax': '@property --tier type(<length> | <percentage>): 0px; .a { transition: --tier 200ms; }',
        'a typed registration with omitted initial-value': '@property --tier { syntax: "<integer>"; } .a { transition: --tier 200ms; }',
        'a conditional untyped registration cannot disprove a typed registration': '@property --tier <integer>: 0; @media (width > 10px) { @property --tier; } .a { transition: --tier 200ms; }',
        'unregistered color values can animate discretely in keyframes': '@keyframes highlight { from { --ink: blue; } to { --ink: green; } } .a { animation: highlight 1s; color: var(--ink); }',
        'style() evaluates unregistered numeric operands': '.panel { --count: 2; } @container style(mod(var(--count), 2) = 0) { .a { display: grid; } }',
        'an escaped inline style() query also uses unregistered operands': String.raw`.a { --tier: 1; opacity: if(st\79le(--tier > 0): 1; else: 0); }`,
        'allow-discrete transition skipped': '.a { transition: --state 200ms allow-discrete; }',
        'an important all reset cancels the named transition': '.a { all: initial !important; transition: --state 200ms; }',
        'important behavior longhand wins over a later shorthand': '.a { transition-behavior: allow-discrete !important; transition: --state 200ms; }',
        'externally registered property': '.a { transition: --js-registered 200ms; }',
        'viewport units are independent of element styles': '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: 100dvb; }',
        'viewport calculations are independent of element styles': '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: calc(100vh - 10px); }',
        'the native descriptor rule owns block var() initial values': '@property --gap { syntax: "<length>"; inherits: false; initial-value: var(--space, 1em); }',
    },
    reject: {
        'a later all reset clears transition behavior without clearing an important property': {
            code: `.a { transition-behavior: allow-discrete;
transition-property: «--state» !important;
all: unset; transition-duration: 200ms; }`,
            text: 'Use an interpolable @property or allow-discrete to transition "--state" in transition-property',
        },
        'checks the behavior for the same transition-property list slot': { code: '.a { transition-property: --color, «--step»; transition-behavior: allow-discrete, normal; }', text: 'Use an interpolable @property or allow-discrete to transition "--step" in transition-property' },
        'only a universal registration does not enable normal transitions': { code: '@property --step; .a { transition: «--step» 200ms; }', text: 'Use an interpolable @property or allow-discrete to transition "--step" in transition' },
        'a later transition shorthand resets an earlier behavior longhand': { code: '.a { transition-behavior: allow-discrete; transition: «--step» 200ms; }', text: 'Use an interpolable @property or allow-discrete to transition "--step" in transition' },
        'a later behavior longhand overrides shorthand behavior': { code: '.a { transition: «--step» 200ms allow-discrete; transition-behavior: normal; }', text: 'Use an interpolable @property or allow-discrete to transition "--step" in transition' },
        'unregistered transition target with an escaped leading hyphen': { code: String.raw`.a { transition: «\2d-tilt» 200ms; }`, text: 'Use an interpolable @property or allow-discrete to transition "--tilt" in transition' },
        'container unit in @property initial-value depends on element styles': { code: '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: «100cqb»; }', text: 'Invalid @property "--hero-h" initial-value "100cqb": must be computationally independent' },
        'a font unit in a shorthand registration has its own source range': { code: '@property --gap <length>: «1rem»;', text: 'Invalid @property "--gap" initial-value "1rem": must be computationally independent' },
        'a CSS-wide keyword cannot be a syntax alternative': { code: '@property --gap { syntax: «"inherit | <length>"»; }', text: 'Invalid @property "--gap" syntax "inherit | <length>"' },
        'typed initial value must match the registered syntax': { code: '@property --gap { syntax: "<length>"; initial-value: «red»; }', text: 'Initial value of @property "--gap" does not match "<length>"' },
        'shorthand initial values cannot depend on a custom property': { code: '@property --gap <length>: «var(--x)»;', text: 'Invalid @property "--gap" initial-value "var(--x)": must be computationally independent' },
        'unregistered property in transition ignores commented allow-discrete': { code: '.a { transition: «--progress» 200ms; transition-behavior: normal /* allow-discrete */; }', text: 'Use an interpolable @property or allow-discrete to transition "--progress" in transition' },
    },
});
