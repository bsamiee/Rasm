import { testRule } from '#/harness';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('blink-compositor-traps', {
    accept: {
        'backdrop-filter isolated on ::before pseudo-element': '.shell { &::before { backdrop-filter: blur(8px); } .inner { backdrop-filter: blur(4px); } }',
        'custom property --opacity in transition is not opacity': '.panel { transition: --opacity 200ms; .chip { backdrop-filter: blur(6px); } }',
        'opacity: 100% does not isolate': '.panel { opacity: 100%; .chip { backdrop-filter: blur(6px); } }',
        'will-change transform forms a stacking context without forming a backdrop root': '.panel { will-change: transform; .chip { backdrop-filter: blur(6px); } }',
        'paint containment clips painting without establishing a backdrop root': '.panel { contain: paint; .chip { backdrop-filter: blur(6px); } }',
        'CSS nesting can name an adjacent sibling outside the backdrop root': '.panel { opacity: .9; & + .chip { backdrop-filter: blur(6px); } }',
        'Light DOM @property registration': '@property --x { syntax: "<number>"; inherits: false; initial-value: 0; } .a { opacity: 1; }',
        'Light DOM @property alongside ::part selector': '@property --tone { syntax: "<color>"; inherits: false; initial-value: black; } x-card::part(title) { color: var(--tone); }',
        'a sheet for both the document and a shadow root': ':root, :host { color: red; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }',
        'field-sizing on a control its options bound': 'select { field-sizing: content; }',
        'bounded field-sizing: content': 'textarea { field-sizing: content; max-inline-size: 40ch; }',
        '@starting-style with allow-discrete': '.popover { transition: display 200ms allow-discrete, opacity 200ms; @starting-style { opacity: 0; } }',
        'a later all reset cancels the starting-style transition': '.dialog { transition: display 200ms; all: unset; @starting-style { opacity: 0; } }',
        'scroll-state() with matching container-type': '.sticky { container-type: scroll-state; } @container scroll-state(stuck: top) { .bar { opacity: 0.9; } }',
        'named scroll-state container query ignored': '@container header scroll-state(stuck: top) { .bar { opacity: 0.9; } }',
    },
    reject: {
        'a refinement still belongs to the original backdrop root': { code: '.panel { opacity: .9; &:hover { .chip { «backdrop-filter: blur(6px);» } } }', text: 'Nested backdrop-filter inside ancestor "opacity" breaks Blink compositor readback; isolate blur on ::before/::after' },
        'a contextual prefix leaves the panel as an ancestor': { code: '.panel { opacity: .9; .host & > .chip { «backdrop-filter: blur(6px);» } }' },
        'an expanded selector list keeps each child inside its backdrop root': { code: '.panel, .drawer { opacity: .9; & > .chip { «backdrop-filter: blur(6px);» } }' },
        'nested backdrop-filter inside will-change: opacity ancestor': { code: '.panel { will-change: opacity; .chip { «backdrop-filter: blur(6px);» } }', text: 'Nested backdrop-filter inside ancestor "will-change" breaks Blink compositor readback; isolate blur on ::before/::after' },
        'nested backdrop-filter inside mask ancestor': { code: '.panel { mask: linear-gradient(black, transparent); .chip { «backdrop-filter: blur(6px);» } }', text: 'Nested backdrop-filter inside ancestor "mask" breaks Blink compositor readback; isolate blur on ::before/::after' },
        '@property inside Shadow DOM (:host) stylesheet': { code: ':host { display: block; } «@property --tone { syntax: "<color>"; inherits: false; initial-value: black; }»', text: '@property "--tone" inside Shadow DOM (:host) stylesheet is ignored or leaks globally in Blink; move to document stylesheet' },
        'unbounded field-sizing: content': { code: 'input { «field-sizing: content;» }', text: '"field-sizing: content" without a definite size or max-size allows unbounded input expansion' },
        '@starting-style with discrete transition missing allow-discrete': { code: '.dialog { transition: display 200ms, opacity 200ms; «@starting-style { opacity: 0; }» }', text: '@starting-style transitions discrete property "display" without "allow-discrete"' },
        '@starting-style does not trust allow-discrete inside a comment': { code: '.dialog { transition: display 200ms; transition-behavior: normal /* allow-discrete */; «@starting-style { opacity: 0; }» }', text: '@starting-style transitions discrete property "display" without "allow-discrete"' },
        '@starting-style reads the behavior for the matching discrete property': { code: '.dialog { transition: opacity 200ms, display 200ms; transition-behavior: allow-discrete, normal; «@starting-style { opacity: 0; }» }', text: '@starting-style transitions discrete property "display" without "allow-discrete"' },
        'unnamed scroll-state() without container-type: scroll-state': { code: '«@container scroll-state(stuck: top) { .bar { opacity: 0.9; } }»', text: 'Unnamed @container scroll-state() has no matching "container-type: scroll-state" declaration' },
    },
});

testRule('blink-compositor-traps', {
    setting: [true, { nestedBackdropFilter: false, unboundedFieldSizing: false, startingStyleDiscrete: false, scrollStateWithoutContainer: false }],
    accept: {
        'disabled traps do not report': '.panel { opacity: 0.5; .chip { backdrop-filter: blur(4px); } } input { field-sizing: content; } .d { transition: display 200ms; @starting-style { opacity: 0; } } @container scroll-state(stuck: top) { .b { opacity: 1; } }',
    },
});

testRule('blink-compositor-traps', {
    setting: [true, { allowSharedSheets: [String.raw`/shared\.css$/`] }],
    file: '/repo/shared.css',
    accept: {
        'shared sheet allowed for shadow @property': ':host { display: block; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }',
    },
});

testRule('blink-compositor-traps', {
    setting: [true, { allowSharedSheets: [String.raw`/shared\.css$/`] }],
    file: '/repo/local.css',
    reject: {
        'non-shared shadow sheet still reports @property': { code: ':host { display: block; } «@property --tone { syntax: "<color>"; inherits: false; initial-value: black; }»', text: '@property "--tone" inside Shadow DOM (:host) stylesheet is ignored or leaks globally in Blink; move to document stylesheet' },
    },
});
