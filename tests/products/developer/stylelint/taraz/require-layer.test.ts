import { testRule } from '#/harness';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('require-layer', {
    setting: [true, { noFragmentedLayers: false }],
    accept: {
        'a repeated block': '@layer components; @layer components { .tab { opacity: 1; } } @layer components { .label { overflow: clip; } }',
    },
});

testRule('require-layer', {
    accept: {
        'rule inside named @layer': '@layer reset, components; @layer components { .card { display: block; } }',
        '@keyframes stops outside @layer': '@keyframes fade { 0% { opacity: 0; } 100% { opacity: 1; } }',
        'top-level @property and @font-face': '@property --scale { syntax: "<number>"; inherits: false; initial-value: 1; }',
    },
    reject: {
        'unlayered top-level rule': { code: '«:host { display: block; }»', text: 'Expected rule ":host" to be nested inside a named @layer' },
        'rule inside anonymous @layer': { code: '@layer { «.card { display: block; }» }', text: 'Expected rule ".card" to be nested inside a named @layer' },
        'rule inside top-level @media without @layer': { code: '@media (width >= 40rem) { «.card { display: block; }» }', text: 'Expected rule ".card" to be nested inside a named @layer' },
    },
});

testRule('require-layer', {
    accept: {
        'statement declaration plus single block opening': '@layer tokens, components.buttons; @layer components.buttons { .a { display: block; } }',
        'nested sub-layer under a declared dotted layer': '@layer tokens, components.buttons; @layer components.buttons.primary { .btn { display: inline-flex; } }',
        'a layer reopened in disjoint media branches retains its conditions': '@layer components; @media screen { @layer components { .a { display: grid; } } } @media print { @layer components { .b { display: block; } } }',
        'a conditional order statement does not impose an unconditional order': '@media print { @layer paper; } @layer screen { .a { display: grid; } }',
        'equivalent escaped names share the same order entry': String.raw`@layer tokens, comp\6f nents; @layer components { .a { display: grid; } }`,
    },
    reject: {
        'a conditional order entry cannot admit an unconditional layer': {
            code: '@layer tokens; @media print { @layer paper; } @layer «paper» { .a { display: grid; } }',
            text: 'Layer "paper" is missing from the @layer order statement. Add the layer to the order or use a declared layer',
            fixed: '@layer tokens, paper; @media print { @layer paper; } @layer paper { .a { display: grid; } }',
        },
        'sibling sub-layer missing from the order statement': {
            code: '@layer tokens, components.buttons; @layer «components.cards» { .a { display: block; } }',
            text: 'Layer "components.cards" is missing from the @layer order statement. Add the layer to the order or use a declared layer',
            fixed: '@layer tokens, components.buttons, components.cards; @layer components.cards { .a { display: block; } }',
        },
        'duplicate @layer block reopening': {
            code: '@layer components.buttons { .a { display: block; } } «@layer components.buttons { .b { display: grid; } }»',
            text: 'Unexpected duplicate @layer "components.buttons" block in the same context. Consolidate into one block',
            fixed: '@layer components.buttons { .a { display: block; } .b { display: grid; } }',
        },
        'an escaped dot in an identifier does not create a sub-layer': {
            code: String.raw`@layer theme\.nested, theme.other; @layer «theme.nested» { .a { display: grid; } }`,
            text: 'Layer "theme.nested" is missing from the @layer order statement. Add the layer to the order or use a declared layer',
            fixed: String.raw`@layer theme\.nested, theme.other, theme.nested; @layer theme.nested { .a { display: grid; } }`,
        },
        'duplicate blocks within the same media query can be consolidated': {
            code: '@media print { @layer paper { .a { display: block; } } «@layer paper { .b { display: grid; } }» }',
            text: 'Unexpected duplicate @layer "paper" block in the same context. Consolidate into one block',
            fixed: '@media print { @layer paper { .a { display: block; } .b { display: grid; } } }',
        },
    },
});
