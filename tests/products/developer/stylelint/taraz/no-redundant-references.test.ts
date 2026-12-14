import { harness } from '#/harness';

// --- [COMPOSITION] ---------------------------------------------------------------------

harness.createTestRule({ ruleName: 'taraz/no-redundant-references' })({
    description: 'reports a redundant fallback lookup and local forwarding that can be removed within one function body',
    config: true,
    accept: [
        { code: '.a { width: var(--Width, var(--width, 2px)); }' },
        { code: '.a { width: var(--width, max(var(--width), 2px)); }' },
        { code: '.parent { --alias: var(--base); } .child { --base: 8px; width: var(--alias); }' },
        { code: '@custom-media --sidebar (--wide); @custom-media --wide (width > 48rem);' },
        { code: '@function --scale(--factor, --m <number>) { --m: var(--factor); result: var(--m); }' },
        { code: '@function --scale(--factor) { --m: var(--factor, 2); result: var(--m); }' },
        { code: '@function --scale(--factor) { --m: var(--factor); @media (width > 48rem) { --m: 2; } result: var(--m); }' },
        { code: '@function --scale(--factor) { --m: var(--factor); result: --read(var(--m)); }' },
        { code: '@function --scale(--factor) { --m: var(--factor); result: calc(var(--m) + var(var(--key))); }' },
        { code: '@function --scale(--factor) { --m: var(--factor); result: if(style(--m: 1): var(--m); else: 0); }' },
        { code: '@function --scale() { --factor: var(--m); --m: var(--factor); result: var(--m, 2); }' },
    ],
    reject: [
        {
            code: '.a { width: var(--width, var(--width, 2px)); }',
            fixed: '.a { width: var(--width, 2px); }',
            message: 'Fallback repeats the lookup of "--width", keep one var() (taraz/no-redundant-references)',
            line: 1,
            column: 26,
            endLine: 1,
            endColumn: 43,
        },
        {
            code: String.raw`.a { width: var(--wide, V\41 R(--w\69 de,)); }`,
            fixed: '.a { width: var(--wide, ); }',
            message: 'Fallback repeats the lookup of "--wide", keep one var() (taraz/no-redundant-references)',
            line: 1,
            column: 25,
            endLine: 1,
            endColumn: 43,
        },
        {
            code: '@function --scale(--factor <number>) { --m: var(--factor); result: calc(2 * var(--m)); }',
            fixed: '@function --scale(--factor <number>) { result: calc(2 * var(--factor)); }',
            message: 'Local custom property "--m" forwards "--factor", read the source directly (taraz/no-redundant-references)',
            line: 1,
            column: 45,
            endLine: 1,
            endColumn: 58,
        },
        {
            code: '@function --scale() { --factor: 3; --m: var(--factor); result: calc(2 * var(--m)); }',
            fixed: '@function --scale() { --factor: 3; result: calc(2 * var(--factor)); }',
            message: 'Local custom property "--m" forwards "--factor", read the source directly (taraz/no-redundant-references)',
            line: 1,
            column: 41,
            endLine: 1,
            endColumn: 54,
        },
    ],
});
