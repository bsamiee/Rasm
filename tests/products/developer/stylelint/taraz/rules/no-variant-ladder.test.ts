import { testRule } from '#/rule-tester';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-variant-ladder', {
    accept: {
        'custom-property-only hook map (idiomatic parameterized pattern)': '.badge[data-tone="info"] { --tone: var(--info); } .badge[data-tone="warn"] { --tone: var(--warn); } .badge[data-tone="danger"] { --tone: var(--danger); }',
        'interactive state selectors exempt': '.btn[data-tone="info"]:hover { color: a; background: b; } .btn[data-tone="warn"]:hover { color: c; background: d; } .btn[data-tone="danger"]:hover { color: e; background: f; }',
        'diverging layout display modes exempt': '.view[data-mode="grid"] { display: grid; gap: 1rem; } .view[data-mode="list"] { display: flex; gap: 1rem; } .view[data-mode="hidden"] { display: none; gap: 0; }',
        'each variant has a distinct declaration shape': '.btn--a { color: var(--a); background: var(--bg); border: 0; padding: 1em; } .btn--b { color: var(--b); background: var(--bg); border: 0; padding: 1em; margin: 0; } .btn--c { color: var(--c); background: var(--bg); border: 0; padding: 1em; display: flex; }',
    },
    reject: {
        'BEM element modifiers share the element family': {
            code: '«.menu__row--compact { padding: 4px; gap: 4px; }» .menu__row--wide { padding: 8px; gap: 8px; }',
            text: 'Found 2 variant rules on ".menu__row--*" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors',
        },
        'keeps attribute match flags in the selector family': {
            code: '.badge[data-tone="info" i] { color: a; background: b; } «.badge[data-tone="warn"] { color: c; background: d; }» .badge[data-tone="danger"] { color: e; background: f; }',
            text: 'Found 2 variant rules on ".badge[data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors',
        },
        'preserves spaces inside other attribute values': {
            code: '.badge[data-kind="a  b"][data-tone="info"] { color: a; background: b; } «.badge[data-kind="a b"][data-tone="warn"] { color: c; background: d; }» .badge[data-kind="a b"][data-tone="danger"] { color: e; background: f; }',
            text: 'Found 2 variant rules on ".badge[data-kind="a b"][data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors',
        },
        'two variants repeat the same set of declarations': {
            code: '«.badge[data-tone="info"] { color: var(--a); background: var(--b); }» .badge[data-tone="warn"] { color: var(--c); background: var(--d); }',
            text: 'Found 2 variant rules on ".badge[data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors',
        },
        'detects 3-variant cluster even when the first rule in the family is an outlier': {
            code: '.badge[data-tone="reset"] { font-size: 1rem; line-height: 1.5; } «.badge[data-tone="info"] { background: var(--a); color: var(--b); }» .badge[data-tone="warn"] { background: var(--c); color: var(--d); } .badge[data-tone="danger"] { background: var(--e); color: var(--f); }',
            text: 'Found 3 variant rules on ".badge[data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors',
        },
        'canonicalizes prefix-overlapping BEM class selectors without string corruption': {
            code: '«.btn--a.btn--ab { padding: 4px; font-size: 12px; }» .btn--b.btn--ab { padding: 8px; font-size: 14px; } .btn--c.btn--ab { padding: 12px; font-size: 16px; }',
            text: 'Found 3 variant rules on ".btn--*.btn--ab" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors',
        },
        'finds the varying attribute after a shared attribute': {
            code: '«.badge[data-kind="solid"][data-tone="info"] { color: a; background: b; }» .badge[data-kind="solid"][data-tone="warn"] { color: c; background: d; } .badge[data-kind="solid"][data-tone="danger"] { color: e; background: f; }',
            text: 'Found 3 variant rules on ".badge[data-kind="solid"][data-tone=*]" duplicating standard CSS properties. Parameterize with custom properties, if(), typed attr(), or relative colors',
        },
    },
});

testRule('no-variant-ladder', {
    accept: {
        'fewer than 3 siblings': '.item:nth-child(1) { transition-delay: 0ms; } .item:nth-child(2) { transition-delay: 50ms; }',
        'periodic An+B parity selectors': '.row:nth-child(odd) { opacity: 0.9; } .row:nth-child(even) { opacity: 1; } .row:nth-child(3n+1) { opacity: 0.8; }',
        'filtered :nth-child(k of S) not equivalent to sibling-index()': '.item:nth-child(1 of .active) { order: 1; } .item:nth-child(2 of .active) { order: 2; } .item:nth-child(3 of .active) { order: 3; }',
        'non-numeric keyword values': '.slot:nth-child(1) { grid-area: header; } .slot:nth-child(2) { grid-area: main; } .slot:nth-child(3) { grid-area: footer; }',
        'negated positions select overlapping sets instead of one index each': '.item:not(:nth-child(1)) { order: 1; } .item:not(:nth-child(2)) { order: 2; } .item:not(:nth-child(3)) { order: 3; }',
        'different cascade priorities cannot share one indexed declaration': '.item:nth-child(1) { order: 1 !important; } .item:nth-child(2) { order: 2; } .item:nth-child(3) { order: 3; }',
        'equivalent decimal spellings give every index the same value': '.item:nth-child(1) { opacity: 0.4; } .item:nth-child(2) { opacity: .4; } .item:nth-child(3) { opacity: 4e-1; }',
    },
    reject: {
        'CSS math functions can supply known points of the progression': {
            code: '«.item:nth-child(1) { inline-size: min(2em, 3em); }» .item:nth-child(2) { inline-size: calc(2 * 2em); } .item:nth-child(3) { inline-size: 6em; }',
            text: 'Found 3 indexed rules assigning "inline-size" on ".item:nth-child(*)". Share the declaration with sibling-index() and retain the matching indices',
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { inline-size: calc(2em * sibling-index()); }',
        },
        'uses exact decimal arithmetic for a linear sequence': {
            code: '«.item:nth-child(1) { opacity: 0.1; }» .item:nth-child(2) { opacity: 0.2; } .item:nth-child(3) { opacity: 0.3; }',
            text: 'Found 3 indexed rules assigning "opacity" on ".item:nth-child(*)". Share the declaration with sibling-index() and retain the matching indices',
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { opacity: calc(0.1 * sibling-index()); }',
        },
        'derives reverse positions using sibling-count()': {
            code: '«.item:nth-last-child(1) { order: 2; }» .item:nth-last-child(2) { order: 4; } .item:nth-last-child(3) { order: 6; }',
            text: 'Found 3 indexed rules assigning "order" on ".item:nth-last-child(*)". Share the declaration with calc(sibling-count() - sibling-index() + 1) and retain the matching indices',
            fixed: '.item:nth-last-child(1), .item:nth-last-child(2), .item:nth-last-child(3) { order: calc(2 * (sibling-count() - sibling-index() + 1)); }',
        },
        '3-rule transition-delay stagger ladder': {
            code: '«.item:nth-child(1) { transition-delay: 0ms; }» .item:nth-child(2) { transition-delay: 50ms; } .item:nth-child(3) { transition-delay: 100ms; }',
            text: 'Found 3 indexed rules assigning "transition-delay" on ".item:nth-child(*)". Share the declaration with sibling-index() and retain the matching indices',
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { transition-delay: calc(0.05s * sibling-index() - 0.05s); }',
        },
        'keeps nonlinear values on the existing pseudo-element selectors': {
            code: '«.item:nth-child(1)::before { opacity: 0.2; }» .item:nth-child(2)::before { opacity: 0.5; } .item:nth-child(3)::before { opacity: 0.9; }',
            text: 'Found 3 indexed rules assigning "opacity" on ".item:nth-child(*)::before". Share the declaration through a custom property and retain the index selectors',
        },
        'retains the selected indices in a sparse linear sequence': {
            code: '«.item:nth-child(1) { order: 2; }» .item:nth-child(3) { order: 6; } .item:nth-child(7) { order: 14; }',
            text: 'Found 3 indexed rules assigning "order" on ".item:nth-child(*)". Share the declaration with sibling-index() and retain the matching indices',
            fixed: '.item:nth-child(1), .item:nth-child(3), .item:nth-child(7) { order: calc(2 * sibling-index()); }',
        },
        'keeps parent indices on the parent selectors': {
            code: '«.item:nth-child(1) .label { order: 1; }» .item:nth-child(2) .label { order: 2; } .item:nth-child(3) .label { order: 3; }',
            text: 'Found 3 indexed rules assigning "order" on ".item:nth-child(*) .label". Share the declaration through a custom property and retain the index selectors',
        },
    },
});

testRule('no-variant-ladder', {
    setting: [true, { includeNthOfType: true }],
    reject: {
        ':nth-of-type ladder when enabled': { code: '«li:nth-of-type(1) { z-index: 1; }» li:nth-of-type(2) { z-index: 2; } li:nth-of-type(3) { z-index: 3; }', text: 'Found 3 indexed rules assigning "z-index" on "li:nth-of-type(*)". Share the declaration through a custom property and retain the index selectors' },
    },
});
