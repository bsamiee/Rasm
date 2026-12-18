import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('require-layer', { setting: [true, { noFragmentedLayers: false }], accept: { 'repeated layer blocks when noFragmentedLayers is false': '@layer components; @layer components { .tab { opacity: 1; } } @layer components { .label { overflow: clip; } }' } });

testRule('require-layer', {
    accept: {
        'rule nested inside a named @layer': '@layer reset, components; @layer components { .card { display: block; } }',
        'top-level @keyframes stops outside @layer': '@keyframes fade { 0% { opacity: 0; } 100% { opacity: 1; } }',
        'top-level @property registration outside @layer': '@property --scale { syntax: "<number>"; inherits: false; initial-value: 1; }',
    },
    reject: {
        'unlayered top-level rule': { code: '«:host { display: block; }»', messages: /rule ":host" to be nested inside a named @layer/v },
        'rule inside an anonymous @layer': { code: '@layer { «.card { display: block; }» }', messages: /rule "\.card" to be nested inside a named @layer/v },
        'rule inside top-level @media outside @layer': { code: '@media (width >= 40rem) { «.card { display: block; }» }', messages: /rule "\.card" to be nested inside a named @layer/v },
    },
});

testRule('require-layer', {
    accept: {
        'statement order plus single matching block': '@layer tokens, components.buttons; @layer components.buttons { .a { display: block; } }',
        'sub-layer nested under a declared dotted layer': '@layer tokens, components.buttons; @layer components.buttons.primary { .btn { display: inline-flex; } }',
        'same layer opened in disjoint media contexts': '@layer components; @media screen { @layer components { .a { display: grid; } } } @media print { @layer components { .b { display: block; } } }',
        'conditional order statement does not constrain unconditional layers': '@media print { @layer paper; } @layer screen { .a { display: grid; } }',
        'escaped layer name matching order entry': String.raw`@layer tokens, comp\6f nents; @layer components { .a { display: grid; } }`,
    },
    reject: {
        'unconditional layer missing from top-level order even when listed in @media': {
            code: '@layer tokens; @media print { @layer paper; } @layer «paper» { .a { display: grid; } }',
            messages: /Layer "paper" is missing from the @layer order/v,
            fixed: '@layer tokens, paper; @media print { @layer paper; } @layer paper { .a { display: grid; } }',
        },
        'sibling sub-layer missing from the order statement': {
            code: '@layer tokens, components.buttons; @layer «components.cards» { .a { display: block; } }',
            messages: /Layer "components\.cards" is missing from the @layer order/v,
            fixed: '@layer tokens, components.buttons, components.cards; @layer components.cards { .a { display: block; } }',
        },
        'duplicate @layer block reopening in the same context': {
            code: '@layer components.buttons { .a { display: block; } } «@layer components.buttons { .b { display: grid; } }»',
            messages: /duplicate @layer "components\.buttons"/v,
            fixed: '@layer components.buttons { .a { display: block; } .b { display: grid; } }',
        },
        'escaped literal dot in order entry does not declare a dotted sub-layer': {
            code: String.raw`@layer theme\.nested, theme.other; @layer «theme.nested» { .a { display: grid; } }`,
            messages: /Layer "theme\.nested" is missing from the @layer order/v,
            fixed: String.raw`@layer theme\.nested, theme.other, theme.nested; @layer theme.nested { .a { display: grid; } }`,
        },
        'duplicate @layer blocks inside the same @media context': { code: '@media print { @layer paper { .a { display: block; } } «@layer paper { .b { display: grid; } }» }', messages: /duplicate @layer "paper"/v, fixed: '@media print { @layer paper { .a { display: block; } .b { display: grid; } } }' },
    },
});
