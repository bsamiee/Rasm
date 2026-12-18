import { testRule } from '#/rule-tester';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-redundant-references', {
    accept: {
        'lookups and forwards that differ in name, scope, or evaluation': [
            '.a { width: var(--Width, var(--width, 2px)); }',
            '.a { width: var(--width, max(var(--width), 2px)); }',
            '.parent { --alias: var(--base); } .child { --base: 8px; width: var(--alias); }',
            '@custom-media --sidebar (--wide); @custom-media --wide (width > 48rem);',
            '@function --scale(--factor, --m <number>) { --m: var(--factor); result: var(--m); }',
            '@function --scale(--factor) { --m: var(--factor, 2); result: var(--m); }',
            '@function --scale(--factor) { --m: var(--factor); @media (width > 48rem) { --m: 2; } result: var(--m); }',
            '@function --scale(--factor) { --m: var(--factor); result: --read(var(--m)); }',
            '@function --scale(--factor) { --m: var(--factor); result: calc(var(--m) + var(var(--key))); }',
            '@function --scale(--factor) { --m: var(--factor); result: if(style(--m: 1): var(--m); else: 0); }',
            '@function --scale() { --factor: var(--m); --m: var(--factor); result: var(--m, 2); }',
        ],
    },
    reject: {
        'a repeated lookup with its own fallback': { code: '.a { width: var(--width, «var(--width, 2px)»); }', text: 'Fallback repeats the lookup of "--width", keep one var()', fixed: '.a { width: var(--width, 2px); }' },
        'an escaped lookup with an empty fallback': { code: String.raw`.a { width: var(--wide, «V\41 R(--w\69 de,)»); }`, fixed: '.a { width: var(--wide, ); }' },
        'a local that forwards a parameter': { code: '@function --scale(--factor <number>) { --m: «var(--factor)»; result: calc(2 * var(--m)); }', text: 'Local custom property "--m" forwards "--factor", read the source directly', fixed: '@function --scale(--factor <number>) { result: calc(2 * var(--factor)); }' },
        'a local that forwards another local': { code: '@function --scale() { --factor: 3; --m: «var(--factor)»; result: calc(2 * var(--m)); }', fixed: '@function --scale() { --factor: 3; result: calc(2 * var(--factor)); }' },
    },
});
