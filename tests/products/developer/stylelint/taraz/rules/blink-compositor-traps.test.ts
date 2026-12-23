import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('blink-compositor-traps', {
    accept: {
        'backdrop-filter isolated on ::before pseudo-element': '.shell { &::before { backdrop-filter: blur(8px); } .inner { backdrop-filter: blur(4px); } }',
        'custom property --opacity in transition': '.panel { transition: --opacity 200ms; .chip { backdrop-filter: blur(6px); } }',
        'opacity 100% does not create a backdrop root': '.panel { opacity: 100%; .chip { backdrop-filter: blur(6px); } }',
        'will-change transform does not create a backdrop root': '.panel { will-change: transform; .chip { backdrop-filter: blur(6px); } }',
        'paint containment does not create a backdrop root': '.panel { contain: paint; .chip { backdrop-filter: blur(6px); } }',
        'adjacent sibling nested outside the backdrop root': '.panel { opacity: .9; & + .chip { backdrop-filter: blur(6px); } }',
        'document @property registration': '@property --x { syntax: "<number>"; inherits: false; initial-value: 0; } .a { opacity: 1; }',
        'document @property alongside ::part selector': '@property --tone { syntax: "<color>"; inherits: false; initial-value: black; } x-card::part(title) { color: var(--tone); }',
        'shared document and shadow stylesheet with @property': ':root, :host { color: red; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }',
        'field-sizing on select bounded by its options': 'select { field-sizing: content; }',
        'field-sizing: content bounded by max-inline-size': 'textarea { field-sizing: content; max-inline-size: 40ch; }',
        '@starting-style with allow-discrete transition': '.popover { transition: display 200ms allow-discrete, opacity 200ms; @starting-style { opacity: 0; } }',
        '@starting-style after all reset cancels discrete transition': '.dialog { transition: display 200ms; all: unset; @starting-style { opacity: 0; } }',
        'scroll-state() with matching container-type': '.sticky { container-type: scroll-state; } @container scroll-state(stuck: top) { .bar { opacity: 0.9; } }',
        'named scroll-state container query': '@container header scroll-state(stuck: top) { .bar { opacity: 0.9; } }',
    },
    reject: {
        'nested backdrop-filter inside refined opacity ancestor': { code: '.panel { opacity: .9; &:hover { .chip { «backdrop-filter: blur(6px);» } } }', messages: /ancestor "opacity"/v },
        'nested backdrop-filter inside contextual & ancestor': { code: '.panel { opacity: .9; .host & > .chip { «backdrop-filter: blur(6px);» } }' },
        'nested backdrop-filter inside expanded selector list ancestor': { code: '.panel, .drawer { opacity: .9; & > .chip { «backdrop-filter: blur(6px);» } }' },
        'nested backdrop-filter inside will-change: opacity ancestor': { code: '.panel { will-change: opacity; .chip { «backdrop-filter: blur(6px);» } }', messages: /ancestor "will-change"/v },
        'nested backdrop-filter inside mask ancestor': { code: '.panel { mask: linear-gradient(black, transparent); .chip { «backdrop-filter: blur(6px);» } }', messages: /ancestor "mask"/v },
        '@property inside :host shadow stylesheet': { code: ':host { display: block; } «@property --tone { syntax: "<color>"; inherits: false; initial-value: black; }»', messages: /@property "--tone"/v },
        'unbounded field-sizing: content': { code: 'input { «field-sizing: content;» }', messages: /field-sizing: content/v },
        '@starting-style with discrete transition missing allow-discrete': { code: '.dialog { transition: display 200ms, opacity 200ms; «@starting-style { opacity: 0; }» }', messages: /"display" without "allow-discrete"/v },
        '@starting-style ignoring allow-discrete inside a comment': { code: '.dialog { transition: display 200ms; transition-behavior: normal /* allow-discrete */; «@starting-style { opacity: 0; }» }', messages: /"display" without "allow-discrete"/v },
        '@starting-style matching transition-behavior by slot index': { code: '.dialog { transition: opacity 200ms, display 200ms; transition-behavior: allow-discrete, normal; «@starting-style { opacity: 0; }» }', messages: /"display" without "allow-discrete"/v },
        'unnamed scroll-state() without container-type: scroll-state': { code: '«@container scroll-state(stuck: top) { .bar { opacity: 0.9; } }»', messages: /scroll-state\(\)/v },
    },
});

testRule('blink-compositor-traps', {
    setting: [true, { nestedBackdropFilter: false, shadowRootAtProperty: false, unboundedFieldSizing: false, startingStyleDiscrete: false, scrollStateWithoutContainer: false }],
    accept: {
        'all traps disabled by options':
            '.panel { opacity: 0.5; .chip { backdrop-filter: blur(4px); } } input { field-sizing: content; } .d { transition: display 200ms; @starting-style { opacity: 0; } } @container scroll-state(stuck: top) { .b { opacity: 1; } } :host { display: block; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }',
    },
});

testRule('blink-compositor-traps', { setting: [true, { allowSharedSheets: [String.raw`/shared\.css$/`] }], file: '/repo/shared.css', accept: { 'shadow @property in sheet matched by allowSharedSheets': ':host { display: block; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }' } });

testRule('blink-compositor-traps', {
    setting: [true, { allowSharedSheets: [String.raw`/shared\.css$/`] }],
    file: '/repo/local.css',
    reject: { 'shadow @property in sheet outside allowSharedSheets': { code: ':host { display: block; } «@property --tone { syntax: "<color>"; inherits: false; initial-value: black; }»', messages: /@property "--tone"/v } },
});
