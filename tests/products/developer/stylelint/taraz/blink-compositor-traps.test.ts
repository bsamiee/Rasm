import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/blink-compositor-traps';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });
const testRuleConfig = harness.createTestRuleConfig({ ruleName: RULE_NAME });

testRuleConfig({
    description: 'validates options schema',
    accept: [{ config: true }, { config: [true, { severity: 'warning' }] }, { config: [true, { nestedBackdropFilter: true, shadowRootAtProperty: false, allowSharedSheets: [String.raw`/shared\.css$/`] }] }],
    reject: [{ config: false }, { config: [true, 'bad'] }, { config: [true, { nestedBackdropFilter: 'yes' }] }, { config: [true, { allowSharedSheets: ['/[unclosed/'] }] }, { config: [true, { unknownOption: true }] }],
});

testRule({
    description: 'catches Blink compositor traps while allowing canonical workarounds',
    config: true,
    accept: [
        { description: 'backdrop-filter isolated on ::before pseudo-element', code: '.shell { &::before { backdrop-filter: blur(8px); } .inner { backdrop-filter: blur(4px); } }' },
        { description: 'custom property --opacity in transition is not opacity', code: '.panel { transition: --opacity 200ms; .chip { backdrop-filter: blur(6px); } }' },
        { description: 'animation named opacity-fade is not opacity', code: '.panel { animation: opacity-fade 200ms; .chip { backdrop-filter: blur(6px); } }' },
        { description: 'opacity: 100% does not isolate', code: '.panel { opacity: 100%; .chip { backdrop-filter: blur(6px); } }' },
        { description: 'will-change transform forms a stacking context without forming a backdrop root', code: '.panel { will-change: transform; .chip { backdrop-filter: blur(6px); } }' },
        { description: 'paint containment clips painting without establishing a backdrop root', code: '.panel { contain: paint; .chip { backdrop-filter: blur(6px); } }' },
        { description: 'CSS nesting can name an adjacent sibling outside the backdrop root', code: '.panel { opacity: .9; & + .chip { backdrop-filter: blur(6px); } }' },
        { description: 'a viewport transform alone does not break the readback', code: '.panel { transform: translateZ(0); .chip { backdrop-filter: blur(6px); } }' },
        { description: 'Light DOM @property registration', code: '@property --x { syntax: "<number>"; inherits: false; initial-value: 0; } .a { opacity: 1; }' },
        { description: 'Light DOM @property alongside ::part selector', code: '@property --tone { syntax: "<color>"; inherits: false; initial-value: black; } x-card::part(title) { color: var(--tone); }' },
        { description: 'bounded field-sizing: content', code: 'textarea { field-sizing: content; max-inline-size: 40ch; }' },
        { description: '@starting-style with allow-discrete', code: '.popover { transition: display 200ms allow-discrete, opacity 200ms; @starting-style { opacity: 0; } }' },
        { description: 'scroll-state() with matching container-type', code: '.sticky { container-type: scroll-state; } @container scroll-state(stuck: top) { .bar { opacity: 0.9; } }' },
        { description: 'named scroll-state container query ignored', code: '@container header scroll-state(stuck: top) { .bar { opacity: 0.9; } }' },
    ],
    reject: [
        {
            description: 'nested backdrop-filter inside backdrop-filter ancestor',
            code: '.panel { backdrop-filter: blur(12px); .chip { backdrop-filter: blur(6px); } }',
            message: `Nested backdrop-filter inside ancestor "backdrop-filter" breaks Blink compositor readback; isolate blur on ::before/::after (${RULE_NAME})`,
            line: 1,
            column: 47,
            endLine: 1,
            endColumn: 74,
        },
        {
            description: 'nested backdrop-filter inside opacity < 1 ancestor',
            code: '.panel { opacity: 0.95; .chip { backdrop-filter: blur(6px); } }',
            message: `Nested backdrop-filter inside ancestor "opacity" breaks Blink compositor readback; isolate blur on ::before/::after (${RULE_NAME})`,
            line: 1,
            column: 33,
            endLine: 1,
            endColumn: 60,
        },
        {
            description: 'nested backdrop-filter inside opacity: 50% ancestor',
            code: '.panel { opacity: 50%; .chip { backdrop-filter: blur(6px); } }',
            message: `Nested backdrop-filter inside ancestor "opacity" breaks Blink compositor readback; isolate blur on ::before/::after (${RULE_NAME})`,
            line: 1,
            column: 32,
            endLine: 1,
            endColumn: 59,
        },
        {
            description: 'nested backdrop-filter inside will-change: opacity ancestor',
            code: '.panel { will-change: opacity; .chip { backdrop-filter: blur(6px); } }',
            message: `Nested backdrop-filter inside ancestor "will-change" breaks Blink compositor readback; isolate blur on ::before/::after (${RULE_NAME})`,
            line: 1,
            column: 40,
            endLine: 1,
            endColumn: 67,
        },
        {
            description: 'a sibling combinator between descendants still keeps both within the same backdrop root',
            code: '.panel { opacity: .9; & > .sibling + .chip { backdrop-filter: blur(6px); } }',
            message: `Nested backdrop-filter inside ancestor "opacity" breaks Blink compositor readback; isolate blur on ::before/::after (${RULE_NAME})`,
            line: 1,
            column: 45,
            endLine: 1,
            endColumn: 72,
        },
        {
            description: 'nested backdrop-filter inside clip-path ancestor',
            code: '.panel { clip-path: inset(0); .chip { backdrop-filter: blur(6px); } }',
            message: `Nested backdrop-filter inside ancestor "clip-path" breaks Blink compositor readback; isolate blur on ::before/::after (${RULE_NAME})`,
            line: 1,
            column: 39,
            endLine: 1,
            endColumn: 66,
        },
        {
            description: 'nested backdrop-filter inside mask ancestor',
            code: '.panel { mask: linear-gradient(black, transparent); .chip { backdrop-filter: blur(6px); } }',
            message: `Nested backdrop-filter inside ancestor "mask" breaks Blink compositor readback; isolate blur on ::before/::after (${RULE_NAME})`,
            line: 1,
            column: 61,
            endLine: 1,
            endColumn: 88,
        },
        {
            description: '@property inside Shadow DOM (:host) stylesheet',
            code: ':host { display: block; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }',
            message: `@property "--tone" inside Shadow DOM (:host) stylesheet is ignored or leaks globally in Blink; move to document stylesheet (${RULE_NAME})`,
            line: 1,
            column: 27,
            endLine: 1,
            endColumn: 105,
        },
        {
            description: '@property inside Shadow DOM (::slotted) stylesheet',
            code: '::slotted(p) { display: block; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }',
            message: `@property "--tone" inside Shadow DOM (:host) stylesheet is ignored or leaks globally in Blink; move to document stylesheet (${RULE_NAME})`,
            line: 1,
            column: 34,
            endLine: 1,
            endColumn: 112,
        },
        {
            description: 'unbounded field-sizing: content',
            code: 'input { field-sizing: content; }',
            message: `"field-sizing: content" without a definite size or max-size allows unbounded input expansion (${RULE_NAME})`,
            line: 1,
            column: 9,
            endLine: 1,
            endColumn: 31,
        },
        {
            description: '@starting-style with discrete transition missing allow-discrete',
            code: '.dialog { transition: display 200ms, opacity 200ms; @starting-style { opacity: 0; } }',
            message: `@starting-style transitions discrete property "display" without "allow-discrete" (${RULE_NAME})`,
            line: 1,
            column: 53,
            endLine: 1,
            endColumn: 84,
        },
        {
            description: '@starting-style does not trust allow-discrete inside a comment',
            code: '.dialog { transition: display 200ms; transition-behavior: normal /* allow-discrete */; @starting-style { opacity: 0; } }',
            message: `@starting-style transitions discrete property "display" without "allow-discrete" (${RULE_NAME})`,
            line: 1,
            column: 88,
            endLine: 1,
            endColumn: 119,
        },
        {
            description: 'unnamed scroll-state() without container-type: scroll-state',
            code: '@container scroll-state(stuck: top) { .bar { opacity: 0.9; } }',
            message: `Unnamed @container scroll-state() has no matching "container-type: scroll-state" declaration (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 63,
        },
    ],
});

testRule({
    description: 'respects individual trap toggles and allowSharedSheets',
    config: [
        true,
        {
            nestedBackdropFilter: false,
            unboundedFieldSizing: false,
            startingStyleDiscrete: false,
            scrollStateWithoutContainer: false,
            allowSharedSheets: [String.raw`/shared\.css$/`],
        },
    ],
    accept: [
        { description: 'disabled traps do not report', code: '.panel { opacity: 0.5; .chip { backdrop-filter: blur(4px); } } input { field-sizing: content; } .d { transition: display 200ms; @starting-style { opacity: 0; } } @container scroll-state(stuck: top) { .b { opacity: 1; } }' },
        { description: 'shared sheet allowed for shadow @property', codeFilename: '/repo/shared.css', code: ':host { display: block; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }' },
    ],
    reject: [
        {
            description: 'non-shared shadow sheet still reports @property',
            codeFilename: '/repo/local.css',
            code: ':host { display: block; } @property --tone { syntax: "<color>"; inherits: false; initial-value: black; }',
            message: `@property "--tone" inside Shadow DOM (:host) stylesheet is ignored or leaks globally in Blink; move to document stylesheet (${RULE_NAME})`,
            line: 1,
            column: 27,
            endLine: 1,
            endColumn: 105,
        },
    ],
});
