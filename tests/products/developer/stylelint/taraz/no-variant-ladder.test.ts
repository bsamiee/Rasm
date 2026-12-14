import { harness } from '#/harness';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RULE_NAME = 'taraz/no-variant-ladder';

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = harness.createTestRule({ ruleName: RULE_NAME });

testRule({
    description: 'flags repeated standard-property variant ladders while exempting custom-property hook maps',
    config: true,
    accept: [
        {
            description: 'custom-property-only hook map (idiomatic parameterized pattern)',
            code: '.badge[data-tone="info"] { --tone: var(--info); } .badge[data-tone="warn"] { --tone: var(--warn); } .badge[data-tone="danger"] { --tone: var(--danger); }',
        },
        {
            description: 'interactive state selectors exempt',
            code: '.btn[data-tone="info"]:hover { color: a; background: b; } .btn[data-tone="warn"]:hover { color: c; background: d; } .btn[data-tone="danger"]:hover { color: e; background: f; }',
        },
        {
            description: 'diverging layout display modes exempt',
            code: '.view[data-mode="grid"] { display: grid; gap: 1rem; } .view[data-mode="list"] { display: flex; gap: 1rem; } .view[data-mode="hidden"] { display: none; gap: 0; }',
        },
        {
            description: 'each variant has a distinct declaration shape',
            code: '.btn--a { color: var(--a); background: var(--bg); border: 0; padding: 1em; } .btn--b { color: var(--b); background: var(--bg); border: 0; padding: 1em; margin: 0; } .btn--c { color: var(--c); background: var(--bg); border: 0; padding: 1em; display: flex; }',
        },
        {
            description: 'each variant only sets a separate color value',
            code: '.btn--a { color: var(--a); } .btn--b { color: var(--b); } .btn--c { color: var(--c); }',
        },
    ],
    reject: [
        {
            description: 'BEM element modifiers share the element family',
            code: '.menu__row--compact { padding: 4px; gap: 4px; } .menu__row--wide { padding: 8px; gap: 8px; }',
            message: `Found 2 variant rules on ".menu__row--*" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 1,
        },
        {
            description: 'keeps attribute match flags in the selector family',
            code: '.badge[data-tone="info" i] { color: a; background: b; } .badge[data-tone="warn"] { color: c; background: d; } .badge[data-tone="danger"] { color: e; background: f; }',
            message: `Found 2 variant rules on ".badge[data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 57,
            endLine: 1,
            endColumn: 110,
        },
        {
            description: 'preserves spaces inside other attribute values',
            code: '.badge[data-kind="a  b"][data-tone="info"] { color: a; background: b; } .badge[data-kind="a b"][data-tone="warn"] { color: c; background: d; } .badge[data-kind="a b"][data-tone="danger"] { color: e; background: f; }',
            message: `Found 2 variant rules on ".badge[data-kind="a b"][data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 73,
            endLine: 1,
            endColumn: 143,
        },
        {
            description: 'two variants repeat the same set of declarations',
            code: '.badge[data-tone="info"] { color: var(--a); background: var(--b); } .badge[data-tone="warn"] { color: var(--c); background: var(--d); }',
            message: `Found 2 variant rules on ".badge[data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 68,
        },
        {
            description: '3 attribute variants duplicating standard CSS properties',
            code: '.badge[data-tone="info"] { background: var(--a); color: var(--b); } .badge[data-tone="warn"] { background: var(--c); color: var(--d); } .badge[data-tone="danger"] { background: var(--e); color: var(--f); }',
            message: `Found 3 variant rules on ".badge[data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 68,
        },
        {
            description: '3 BEM modifier variants duplicating standard CSS properties',
            code: '.btn--sm { padding: 4px; font-size: 12px; } .btn--md { padding: 8px; font-size: 14px; } .btn--lg { padding: 12px; font-size: 16px; }',
            message: `Found 3 variant rules on ".btn--*" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 44,
        },
        {
            description: 'detects 3-variant cluster even when the first rule in the family is an outlier',
            code: '.badge[data-tone="reset"] { font-size: 1rem; line-height: 1.5; } .badge[data-tone="info"] { background: var(--a); color: var(--b); } .badge[data-tone="warn"] { background: var(--c); color: var(--d); } .badge[data-tone="danger"] { background: var(--e); color: var(--f); }',
            message: `Found 3 variant rules on ".badge[data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 66,
            endLine: 1,
            endColumn: 133,
        },
        {
            description: 'canonicalizes prefix-overlapping BEM class selectors without string corruption',
            code: '.btn--a.btn--ab { padding: 4px; font-size: 12px; } .btn--b.btn--ab { padding: 8px; font-size: 14px; } .btn--c.btn--ab { padding: 12px; font-size: 16px; }',
            message: `Found 3 variant rules on ".btn--*.btn--ab" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 51,
        },
        {
            description: 'finds the varying attribute after a shared attribute',
            code: '.badge[data-kind="solid"][data-tone="info"] { color: a; background: b; } .badge[data-kind="solid"][data-tone="warn"] { color: c; background: d; } .badge[data-kind="solid"][data-tone="danger"] { color: e; background: f; }',
            message: `Found 3 variant rules on ".badge[data-kind="solid"][data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 73,
        },
    ],
});

testRule({
    description: 'flags indexed :nth-child ladders reducible to Chrome 158 sibling-index()',
    config: true,
    accept: [
        { description: 'fewer than 3 siblings', code: '.item:nth-child(1) { transition-delay: 0ms; } .item:nth-child(2) { transition-delay: 50ms; }' },
        { description: 'periodic An+B parity selectors', code: '.row:nth-child(odd) { opacity: 0.9; } .row:nth-child(even) { opacity: 1; } .row:nth-child(3n+1) { opacity: 0.8; }' },
        { description: 'filtered :nth-child(k of S) not equivalent to sibling-index()', code: '.item:nth-child(1 of .active) { order: 1; } .item:nth-child(2 of .active) { order: 2; } .item:nth-child(3 of .active) { order: 3; }' },
        { description: 'non-numeric keyword values', code: '.slot:nth-child(1) { grid-area: header; } .slot:nth-child(2) { grid-area: main; } .slot:nth-child(3) { grid-area: footer; }' },
        { description: 'negated positions select overlapping sets instead of one index each', code: '.item:not(:nth-child(1)) { order: 1; } .item:not(:nth-child(2)) { order: 2; } .item:not(:nth-child(3)) { order: 3; }' },
        { description: 'different cascade priorities cannot share one indexed declaration', code: '.item:nth-child(1) { order: 1 !important; } .item:nth-child(2) { order: 2; } .item:nth-child(3) { order: 3; }' },
        { description: 'equivalent decimal spellings give every index the same value', code: '.item:nth-child(1) { opacity: 0.4; } .item:nth-child(2) { opacity: .4; } .item:nth-child(3) { opacity: 4e-1; }' },
    ],
    reject: [
        {
            description: 'CSS math functions can supply known points of the progression',
            code: '.item:nth-child(1) { inline-size: min(2em, 3em); } .item:nth-child(2) { inline-size: calc(2 * 2em); } .item:nth-child(3) { inline-size: 6em; }',
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { inline-size: calc(2em * sibling-index()); }',
            message: `Found 3 indexed rules assigning "inline-size" on ".item:nth-child(*)". Share the declaration with sibling-index() and retain the matching indices (${RULE_NAME})`,
            line: 1,
            column: 1,
        },
        {
            description: 'uses exact decimal arithmetic for a linear sequence',
            code: '.item:nth-child(1) { opacity: 0.1; } .item:nth-child(2) { opacity: 0.2; } .item:nth-child(3) { opacity: 0.3; }',
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { opacity: calc(0.1 * sibling-index()); }',
            message: `Found 3 indexed rules assigning "opacity" on ".item:nth-child(*)". Share the declaration with sibling-index() and retain the matching indices (${RULE_NAME})`,
            line: 1,
            column: 1,
        },
        {
            description: 'derives reverse positions using sibling-count()',
            code: '.item:nth-last-child(1) { order: 2; } .item:nth-last-child(2) { order: 4; } .item:nth-last-child(3) { order: 6; }',
            fixed: '.item:nth-last-child(1), .item:nth-last-child(2), .item:nth-last-child(3) { order: calc(2 * (sibling-count() - sibling-index() + 1)); }',
            message: `Found 3 indexed rules assigning "order" on ".item:nth-last-child(*)". Share the declaration with calc(sibling-count() - sibling-index() + 1) and retain the matching indices (${RULE_NAME})`,
            line: 1,
            column: 1,
        },
        {
            description: '3-rule transition-delay stagger ladder',
            code: '.item:nth-child(1) { transition-delay: 0ms; } .item:nth-child(2) { transition-delay: 50ms; } .item:nth-child(3) { transition-delay: 100ms; }',
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { transition-delay: calc(0.05s * sibling-index() - 0.05s); }',
            message: `Found 3 indexed rules assigning "transition-delay" on ".item:nth-child(*)". Share the declaration with sibling-index() and retain the matching indices (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 46,
        },
        {
            description: 'keeps nonlinear values on the existing pseudo-element selectors',
            code: '.item:nth-child(1)::before { opacity: 0.2; } .item:nth-child(2)::before { opacity: 0.5; } .item:nth-child(3)::before { opacity: 0.9; }',
            message: `Found 3 indexed rules assigning "opacity" on ".item:nth-child(*)::before". Share the declaration through a custom property and retain the index selectors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 45,
        },
        {
            description: 'retains the selected indices in a sparse linear sequence',
            code: '.item:nth-child(1) { order: 2; } .item:nth-child(3) { order: 6; } .item:nth-child(7) { order: 14; }',
            fixed: '.item:nth-child(1), .item:nth-child(3), .item:nth-child(7) { order: calc(2 * sibling-index()); }',
            message: `Found 3 indexed rules assigning "order" on ".item:nth-child(*)". Share the declaration with sibling-index() and retain the matching indices (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 33,
        },
        {
            description: 'keeps parent indices on the parent selectors',
            code: '.item:nth-child(1) .label { order: 1; } .item:nth-child(2) .label { order: 2; } .item:nth-child(3) .label { order: 3; }',
            message: `Found 3 indexed rules assigning "order" on ".item:nth-child(*) .label". Share the declaration through a custom property and retain the index selectors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 40,
        },
    ],
});

testRule({
    description: 'supports includeNthOfType option',
    config: [true, { includeNthOfType: true }],
    reject: [
        {
            description: ':nth-of-type ladder when enabled',
            code: 'li:nth-of-type(1) { z-index: 1; } li:nth-of-type(2) { z-index: 2; } li:nth-of-type(3) { z-index: 3; }',
            message: `Found 3 indexed rules assigning "z-index" on "li:nth-of-type(*)". Share the declaration through a custom property and retain the index selectors (${RULE_NAME})`,
            line: 1,
            column: 1,
            endLine: 1,
            endColumn: 34,
        },
    ],
});
