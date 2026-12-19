import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-redundant-references', {
    accept: {
        'inherited alias over a child-redefined property': '.parent { --alias: var(--base); } .child { --base: 8px; width: var(--alias); }',
        'custom media alias referencing another custom media': '@custom-media --sidebar (--wide); @custom-media --wide (width > 48rem);',
        'local assignment targeting a typed parameter': '@function --scale(--factor, --m <number>) { --m: var(--factor); result: var(--m); }',
        'local forwarding a parameter with a fallback': '@function --scale(--factor) { --m: var(--factor, 2); result: var(--m); }',
        'local overridden inside a conditional @media rule': '@function --scale(--factor) { --m: var(--factor); @media (width > 48rem) { --m: 2; } result: var(--m); }',
        'local passed into a dashed function call': '@function --scale(--factor) { --m: var(--factor); result: --read(var(--m)); }',
        'local alongside a dynamic var(var(...)) lookup': '@function --scale(--factor) { --m: var(--factor); result: calc(var(--m) + var(var(--key))); }',
        'local inspected by a style() query': '@function --scale(--factor) { --m: var(--factor); result: if(style(--m: 1): var(--m); else: 0); }',
        'mutually cyclic locals read with a fallback': '@function --scale() { --factor: var(--m); --m: var(--factor); result: var(--m, 2); }',
    },
    reject: {
        'collapses an immediate repeat while preserving case differences and fallback arithmetic': {
            code: '.a { width: var(--width, «var(--width, 2px)»); max-width: var(--Width, var(--width, 30px)); min-width: var(--width, max(var(--width), 5px)); }',
            messages: /repeats the lookup of "--width"/v,
            fixed: '.a { width: var(--width, 2px); max-width: var(--Width, var(--width, 30px)); min-width: var(--width, max(var(--width), 5px)); }',
        },
        'escaped repeated var() with an empty fallback': { code: String.raw`.a { width: var(--wide, «V\41 R(--w\69 de,)»); }`, fixed: '.a { width: var(--wide, ); }' },
        'function local forwarding a parameter unchanged': { code: '@function --scale(--factor <number>) { --m: «var(--factor)»; result: calc(2 * var(--m)); }', messages: /"--m" forwards "--factor"/v, fixed: '@function --scale(--factor <number>) { result: calc(2 * var(--factor)); }' },
        'function local forwarding another local unchanged': { code: '@function --scale() { --factor: 3; --m: «var(--factor)»; result: calc(2 * var(--m)); }', fixed: '@function --scale() { --factor: 3; result: calc(2 * var(--factor)); }' },
    },
});
