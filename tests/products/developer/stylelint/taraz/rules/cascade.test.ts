import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-overridden-declarations', {
    accept: {
        'longhand placed after its shorthand': '.a { transition: display 1s; transition-behavior: allow-discrete; animation: spin 1s; animation-timeline: view(); }',
        'keyframes of one name under a media query': '@keyframes in { from { opacity: 0; } } @media (prefers-reduced-motion: reduce) { @keyframes in { from { opacity: 1; } } }',
        'different case in a keyframe name': '@keyframes Fade { to { opacity: 1; } } @keyframes "fade" { to { opacity: 0; } }',
        'functions under independent conditions': '@function --size() { result: 1rem; } @media print { @function --size() { result: 2rem; } }',
        'definitions of one name and two kinds': '@counter-style --mark { system: cyclic; symbols: "x"; } @property --mark { syntax: "*"; inherits: false; }',
        'a longhand whose loss the host reports itself': '.a { font-variant-caps: small-caps; font: 1rem serif; border-image: none; border: 0; }',
        'longhand untouched by an unrelated shorthand': '.a { text-wrap-style: balance; white-space: nowrap; }',
        'important longhand before a normal shorthand': '.a { transition-behavior: allow-discrete !important; transition: display 1s; }',
        'shorthand in a separate rule': '.a { transition-behavior: allow-discrete; } .b { transition: display 1s; }',
        'nested @starting-style after the final declaration': '.a { opacity: 1; @starting-style { opacity: 0; } }',
        'top-level @starting-style after the rule it starts': '.a { opacity: 1; } @starting-style { .a { opacity: 0; } }',
        'final declaration in a narrower media query': '.a { @starting-style { opacity: 0; } @media print { opacity: 1; } }',
        'final declaration in another layer': '@layer base { @starting-style { .a { opacity: 0; } } } @layer theme { .a { opacity: 1; } }',
    },
    reject: {
        'keyframes a later definition replaces': { code: '«@keyframes in { from { opacity: 0; } }» @keyframes in { from { opacity: 1; } }', messages: /"@keyframes in" below replaces this one/v },
        'quoted and escaped keyframe names with the same value': { code: String.raw`«@keyframes "fa\64 e" { to { opacity: 1; } }» @keyframes fade { to { opacity: 0; } }`, messages: /"@keyframes fade" below/v },
        'a later function replaces even a different signature': { code: '«@function --size() { result: 1rem; }» @function --size(--n) { result: var(--n); }', messages: /"@function --size" below/v },
        'a registration a later shorthand replaces': { code: '«@property --p { syntax: "<number>"; inherits: false; initial-value: 0; }» @property --p <number>: 1;', messages: /"@property --p" below/v },
        'longhands reset by later animation and transition shorthands': { code: '.a { «animation-timeline: view();» «transition-behavior: allow-discrete;» animation: spin 1s; transition: display 1s; }', messages: [/"animation" below resets "animation-timeline"/v, /"transition" below resets "transition-behavior"/v] },
        'a longhand the shorthand resets without setting it': { code: '.a { «animation-trigger: none;» animation: spin 1s; }', messages: /"animation" below resets "animation-trigger"/v },
        'a longhand two shorthands deep': { code: '.a { «border-block-start-color: red;» border-block: 1px solid; }', messages: /"border-block" below resets "border-block-start-color"/v },
        'all resets a normal starting value and preserves important and exempt declarations': { code: '.a { @starting-style { «opacity: 0;» scale: 0 !important; direction: rtl; unicode-bidi: isolate; --origin: 3; } all: unset; }', messages: /"all" below overrides "opacity" in this @starting-style/v },
        'top-level @starting-style overridden by a later shorthand rule for the same selector': { code: '@starting-style { .a { «background-color: red;» } } .a { background: blue; }', messages: /"background" below overrides "background-color" in this @starting-style/v },
    },
});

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
        'a sheet declaring only part of the order up front': '@layer tokens; @media print { @layer paper; } @layer paper { .a { display: grid; } }',
        'a new sublayer following an ordered sibling': '@layer tokens, components.buttons; @layer components.cards { .a { display: block; } }',
        'order with a new name': '@layer base; @layer base, theme;',
        'literal dot and nested layer are independent': String.raw`@layer theme\.nested, theme.other; @layer theme.nested;`,
        'conditional name followed by unconditional order': '@media print { @layer page; } @layer page;',
        'conditional import followed by unconditional order': '@import "print.css" layer(print) print; @layer print;',
        'reopening a layer after another rule': '@layer a { .a { opacity: 1; } } @layer b { .b { opacity: 0; } } @layer a { .c { display: flex; } }',
        'escaped layer name matching order entry': String.raw`@layer tokens, comp\6f nents; @layer components { .a { display: grid; } }`,
    },
    reject: {
        'an order statement repeating a block and an earlier statement': { code: '@layer base, controls; @layer theme { .a { display: block; } } «@layer controls, theme;»', messages: /already established/v },
        'a nested name already stated in dotted form': { code: '@layer base.forms; @layer base { «@layer forms;» }' },
        'a dotted layer establishes its parent with escapes decoded': { code: String.raw`@layer comp\6f nents.cards; «@layer components;»` },
        'repeating a layer named by an unconditional import': { code: '@import "widgets.css" layer(widgets); «@layer widgets;»' },
        'duplicate @layer block reopening in the same context': {
            code: '@layer components.buttons { .a { display: block; } } «@layer components.buttons { .b { display: grid; } }»',
            messages: /duplicate @layer "components\.buttons"/v,
            fixed: '@layer components.buttons { .a { display: block; } .b { display: grid; } }',
        },
        'a layer header comment stays attached': { code: '@layer paper { .a { display: block; } } «@layer /* page */ paper { .b { display: grid; } }»' },
        'duplicate @layer blocks inside the same @media context': { code: '@media print { @layer paper { .a { display: block; } } «@layer paper { .b { display: grid; } }» }', messages: /duplicate @layer "paper"/v, fixed: '@media print { @layer paper { .a { display: block; } .b { display: grid; } } }' },
    },
});
