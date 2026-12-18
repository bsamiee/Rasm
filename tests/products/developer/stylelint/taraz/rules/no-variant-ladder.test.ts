import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-variant-ladder', {
    accept: {
        'custom-property-only variant rules': '.badge[data-tone="info"] { --tone: var(--info); } .badge[data-tone="warn"] { --tone: var(--warn); } .badge[data-tone="danger"] { --tone: var(--danger); }',
        'interactive state pseudo-class variants': '.btn[data-tone="info"]:hover { color: a; background: b; } .btn[data-tone="warn"]:hover { color: c; background: d; } .btn[data-tone="danger"]:hover { color: e; background: f; }',
        'variants with diverging display modes': '.view[data-mode="grid"] { display: grid; gap: 1rem; } .view[data-mode="list"] { display: flex; gap: 1rem; } .view[data-mode="hidden"] { display: none; gap: 0; }',
        'variants with distinct declaration shapes': '.btn--a { color: var(--a); background: var(--bg); border: 0; padding: 1em; } .btn--b { color: var(--b); background: var(--bg); border: 0; padding: 1em; margin: 0; } .btn--c { color: var(--c); background: var(--bg); border: 0; padding: 1em; display: flex; }',
    },
    reject: {
        'BEM element modifiers sharing a family': { code: '«.menu__row--compact { padding: 4px; gap: 4px; }» .menu__row--wide { padding: 8px; gap: 8px; }', messages: /2 variant rules on "\.menu__row--\*"/v },
        'attribute match flags separating selector families': { code: '.badge[data-tone="info" i] { color: a; background: b; } «.badge[data-tone="warn"] { color: c; background: d; }» .badge[data-tone="danger"] { color: e; background: f; }', messages: /2 variant rules on "\.badge\[data-tone=\*\]"/v },
        'internal spaces preserved inside shared attribute values': {
            code: '.badge[data-kind="a  b"][data-tone="info"] { color: a; background: b; } «.badge[data-kind="a b"][data-tone="warn"] { color: c; background: d; }» .badge[data-kind="a b"][data-tone="danger"] { color: e; background: f; }',
            messages: /2 variant rules on "\.badge\[data-kind="a b"\]\[data-tone=\*\]"/v,
        },
        'two attribute variants duplicating standard declarations': { code: '«.badge[data-tone="info"] { color: var(--a); background: var(--b); }» .badge[data-tone="warn"] { color: var(--c); background: var(--d); }', messages: /2 variant rules on "\.badge\[data-tone=\*\]"/v },
        'three-variant cluster following an outlier in the same family': {
            code: '.badge[data-tone="reset"] { font-size: 1rem; line-height: 1.5; } «.badge[data-tone="info"] { background: var(--a); color: var(--b); }» .badge[data-tone="warn"] { background: var(--c); color: var(--d); } .badge[data-tone="danger"] { background: var(--e); color: var(--f); }',
            messages: /3 variant rules on "\.badge\[data-tone=\*\]"/v,
        },
        'prefix-overlapping BEM class modifiers canonicalized cleanly': { code: '«.btn--a.btn--ab { padding: 4px; font-size: 12px; }» .btn--b.btn--ab { padding: 8px; font-size: 14px; } .btn--c.btn--ab { padding: 12px; font-size: 16px; }', messages: /3 variant rules on "\.btn--\*\.btn--ab"/v },
        'varying attribute positioned after a shared attribute': {
            code: '«.badge[data-kind="solid"][data-tone="info"] { color: a; background: b; }» .badge[data-kind="solid"][data-tone="warn"] { color: c; background: d; } .badge[data-kind="solid"][data-tone="danger"] { color: e; background: f; }',
            messages: /3 variant rules on "\.badge\[data-kind="solid"\]\[data-tone=\*\]"/v,
        },
    },
});

testRule('no-variant-ladder', {
    accept: {
        'fewer than three indexed rules': '.item:nth-child(1) { transition-delay: 0ms; } .item:nth-child(2) { transition-delay: 50ms; }',
        'periodic An+B parity selectors': '.row:nth-child(odd) { opacity: 0.9; } .row:nth-child(even) { opacity: 1; } .row:nth-child(3n+1) { opacity: 0.8; }',
        'filtered :nth-child(k of S) selectors': '.item:nth-child(1 of .active) { order: 1; } .item:nth-child(2 of .active) { order: 2; } .item:nth-child(3 of .active) { order: 3; }',
        'non-numeric keyword values across indices': '.slot:nth-child(1) { grid-area: header; } .slot:nth-child(2) { grid-area: main; } .slot:nth-child(3) { grid-area: footer; }',
        'negated :not(:nth-child(k)) selectors': '.item:not(:nth-child(1)) { order: 1; } .item:not(:nth-child(2)) { order: 2; } .item:not(:nth-child(3)) { order: 3; }',
        'indexed rules with mixed !important priorities': '.item:nth-child(1) { order: 1 !important; } .item:nth-child(2) { order: 2; } .item:nth-child(3) { order: 3; }',
        'indexed rules with numerically equivalent constant values': '.item:nth-child(1) { opacity: 0.4; } .item:nth-child(2) { opacity: .4; } .item:nth-child(3) { opacity: 4e-1; }',
    },
    reject: {
        'linear progression evaluated from CSS math functions': {
            code: '«.item:nth-child(1) { inline-size: min(2em, 3em); }» .item:nth-child(2) { inline-size: calc(2 * 2em); } .item:nth-child(3) { inline-size: 6em; }',
            messages: /3 indexed rules assigning "inline-size" on "\.item:nth-child\(\*\)".*sibling-index\(\)/v,
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { inline-size: calc(2em * sibling-index()); }',
        },
        'exact decimal arithmetic for linear opacity progression': {
            code: '«.item:nth-child(1) { opacity: 0.1; }» .item:nth-child(2) { opacity: 0.2; } .item:nth-child(3) { opacity: 0.3; }',
            messages: /3 indexed rules assigning "opacity" on "\.item:nth-child\(\*\)".*sibling-index\(\)/v,
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { opacity: calc(0.1 * sibling-index()); }',
        },
        'reverse :nth-last-child progression using sibling-count()': {
            code: '«.item:nth-last-child(1) { order: 2; }» .item:nth-last-child(2) { order: 4; } .item:nth-last-child(3) { order: 6; }',
            messages: /3 indexed rules assigning "order" on "\.item:nth-last-child\(\*\)".*sibling-count\(\)/v,
            fixed: '.item:nth-last-child(1), .item:nth-last-child(2), .item:nth-last-child(3) { order: calc(2 * (sibling-count() - sibling-index() + 1)); }',
        },
        'linear transition-delay progression with nonzero offset': {
            code: '«.item:nth-child(1) { transition-delay: 0ms; }» .item:nth-child(2) { transition-delay: 50ms; } .item:nth-child(3) { transition-delay: 100ms; }',
            messages: /3 indexed rules assigning "transition-delay" on "\.item:nth-child\(\*\)".*sibling-index\(\)/v,
            fixed: '.item:nth-child(1), .item:nth-child(2), .item:nth-child(3) { transition-delay: calc(0.05s * sibling-index() - 0.05s); }',
        },
        'sparse linear progression retaining matched indices': {
            code: '«.item:nth-child(1) { order: 2; }» .item:nth-child(3) { order: 6; } .item:nth-child(7) { order: 14; }',
            messages: /3 indexed rules assigning "order" on "\.item:nth-child\(\*\)".*sibling-index\(\)/v,
            fixed: '.item:nth-child(1), .item:nth-child(3), .item:nth-child(7) { order: calc(2 * sibling-index()); }',
        },
        'nonlinear progression on pseudo-element selectors without autofixing': {
            code: '«.item:nth-child(1)::before { opacity: 0.2; }» .item:nth-child(2)::before { opacity: 0.5; } .item:nth-child(3)::before { opacity: 0.9; }',
            messages: /3 indexed rules assigning "opacity" on "\.item:nth-child\(\*\)::before".*custom property/v,
        },
        'indexed parent selectors targeting descendants without autofixing': { code: '«.item:nth-child(1) .label { order: 1; }» .item:nth-child(2) .label { order: 2; } .item:nth-child(3) .label { order: 3; }', messages: /3 indexed rules assigning "order" on "\.item:nth-child\(\*\) \.label".*custom property/v },
    },
});

testRule('no-variant-ladder', {
    setting: [true, { includeNthOfType: true }],
    reject: { ':nth-of-type ladder when includeNthOfType is enabled': { code: '«li:nth-of-type(1) { z-index: 1; }» li:nth-of-type(2) { z-index: 2; } li:nth-of-type(3) { z-index: 3; }', messages: /3 indexed rules assigning "z-index" on "li:nth-of-type\(\*\)"/v } },
});
