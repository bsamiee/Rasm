import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('require-typed-property', {
    setting: [true, { registeredProperties: ['--js-registered'] }],
    accept: {
        'typed @property with a comment in the prelude': '@property --tier /* comment */ { syntax: "<integer>"; initial-value: 0; } .a { transition: --tier 200ms; }',
        'typed shorthand registration with a compound syntax': '@property --tier type(<length> | <percentage>): 0px; .a { transition: --tier 200ms; }',
        'typed registration without initial-value': '@property --tier { syntax: "<integer>"; } .a { transition: --tier 200ms; }',
        'conditional untyped registration alongside top-level typed registration': '@property --tier <integer>: 0; @media (width > 10px) { @property --tier; } .a { transition: --tier 200ms; }',
        'unregistered custom property animated discretely in @keyframes': '@keyframes highlight { from { --ink: blue; } to { --ink: green; } } .a { animation: highlight 1s; color: var(--ink); }',
        'unregistered numeric operands in @container style()': '.panel { --count: 2; } @container style(mod(var(--count), 2) = 0) { .a { display: grid; } }',
        'unregistered numeric operands in escaped inline style()': String.raw`.a { --tier: 1; opacity: if(st\79le(--tier > 0): 1; else: 0); }`,
        'allow-discrete transition on unregistered property': '.a { transition: --state 200ms allow-discrete; }',
        'important all reset canceling a later normal transition': '.a { all: initial !important; transition: --state 200ms; }',
        'important allow-discrete longhand beating a later normal shorthand': '.a { transition-behavior: allow-discrete !important; transition: --state 200ms; }',
        'property listed in registeredProperties option': '.a { transition: --js-registered 200ms; }',
        'viewport units in @property initial-value': '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: 100dvb; }',
        'viewport calc() expression in @property initial-value': '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: calc(100vh - 10px); }',
        'block @property var() initial-value deferred to native rule': '@property --gap { syntax: "<length>"; inherits: false; initial-value: var(--space, 1em); }',
    },
    reject: {
        'all reset clearing transition-behavior while keeping important transition-property': {
            code: `.a { transition-behavior: allow-discrete;
transition-property: «--state» !important;
all: unset; transition-duration: 200ms; }`,
            messages: /transition "--state" in transition-property/v,
        },
        'transition-behavior matched by slot position in transition-property list': { code: '.a { transition-property: --color, «--step»; transition-behavior: allow-discrete, normal; }', messages: /transition "--step" in transition-property/v },
        'universal untyped @property in normal transition': { code: '@property --step; .a { transition: «--step» 200ms; }', messages: /transition "--step" in transition(?!-)/v },
        'later transition shorthand resetting earlier allow-discrete longhand': { code: '.a { transition-behavior: allow-discrete; transition: «--step» 200ms; }', messages: /transition "--step" in transition(?!-)/v },
        'later normal transition-behavior overriding shorthand allow-discrete': { code: '.a { transition: «--step» 200ms allow-discrete; transition-behavior: normal; }', messages: /transition "--step" in transition(?!-)/v },
        'escaped leading hyphen in unregistered transition target decoded in diagnostic': { code: String.raw`.a { transition: «\2d-tilt» 200ms; }`, messages: /transition "--tilt" in transition(?!-)/v },
        'commented allow-discrete ignored on unregistered transition': { code: '.a { transition: «--progress» 200ms; transition-behavior: normal /* allow-discrete */; }', messages: /transition "--progress" in transition(?!-)/v },
        'container unit in @property initial-value': { code: '@property --hero-h { syntax: "<length>"; inherits: false; initial-value: «100cqb»; }', messages: /"--hero-h" initial-value "100cqb": must be computationally independent/v },
        'font-relative unit in shorthand @property initial-value': { code: '@property --gap <length>: «1rem»;', messages: /"--gap" initial-value "1rem": must be computationally independent/v },
        'var() dependency in shorthand @property initial-value': { code: '@property --gap <length>: «var(--x)»;', messages: /"--gap" initial-value "var\(--x\)": must be computationally independent/v },
        'CSS-wide keyword in @property syntax alternative': { code: '@property --gap { syntax: «"inherit | <length>"»; }', messages: /"--gap" syntax "inherit \| <length>"/v },
        'initial-value mismatching registered @property syntax': { code: '@property --gap { syntax: "<length>"; initial-value: «red»; }', messages: /"--gap" does not match "<length>"/v },
    },
});
