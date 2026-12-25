import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-discrete-starting-style', {
    accept: { '@starting-style with allow-discrete transition': '.popover { transition: display 200ms allow-discrete, opacity 200ms; @starting-style { opacity: 0; } }', '@starting-style after all reset cancels discrete transition': '.dialog { transition: display 200ms; all: unset; @starting-style { opacity: 0; } }' },
    reject: {
        '@starting-style with discrete transition missing allow-discrete': { code: '.dialog { transition: display 200ms, opacity 200ms; «@starting-style { opacity: 0; }» }', messages: /transition of "display" lacks allow-discrete/v },
        '@starting-style ignoring allow-discrete inside a comment': { code: '.dialog { transition: display 200ms; transition-behavior: normal /* allow-discrete */; «@starting-style { opacity: 0; }» }', messages: /transition of "display" lacks allow-discrete/v },
        '@starting-style matching transition-behavior by slot index': { code: '.dialog { transition: opacity 200ms, display 200ms; transition-behavior: allow-discrete, normal; «@starting-style { opacity: 0; }» }', messages: /transition of "display" lacks allow-discrete/v },
    },
});

testRule('no-layout-animation', {
    accept: {
        'properties a box animates without layout': '.a { transition: translate 1s, scale 1s, rotate 1s, transform 1s, opacity 1s, clip-path 1s, filter 1s, background-color 1s, offset-distance 1s; }',
        'properties a shape animates without layout': 'circle { transition: opacity 1s, fill 1s, stroke 1s, stroke-dashoffset 1s, clip-path 1s; }',
        'transforms of a whole svg': 'svg { transition: translate 1s; }',
        'discrete properties': '.a { transition: display 1s allow-discrete, position 1s, overflow 1s, visibility 1s; }',
        'a border whose color may change alone': '.a { transition: border 1s; }',
        'a transition switched off': '.a { transition: none; } .b { transition: 0s; } .c { transition: height 0s; } .d { transition: inherit; }',
        'a transition read from a custom property': '.a { transition: var(--fade); }',
        'a custom property': '.a { transition: --height 1s; }',
        'a shorthand whose properties a later longhand names': '.a { transition: 1s ease; transition-property: opacity, translate; }',
        'keyframes of a box': '@keyframes in { from { translate: 0 1rem; opacity: 0; } } .a { animation: in 1s; }',
    },
    reject: {
        'the size of a box': { code: '.a { transition: opacity 1s, «height» 1s, «inline-size» 1s; }', messages: [/"height" lays the page out/v, /"inline-size"/v] },
        'insets, margins, tracks, gaps and border widths': { code: '.a { transition-property: «inset-inline-start», «margin», «grid-template-rows», «row-gap», «border-inline-width»; }' },
        'text that wraps anew': { code: '.a { transition: «font-variation-settings» 1s, «letter-spacing» 1s, «text-shadow» 1s; }' },
        'the geometry of a shape': { code: 'circle { transition: «cx» 1s, «r» 1s, «stroke-width» 1s; }', messages: /"cx" of a shape lays its <svg> out/v },
        'transforms of a shape element': { code: 'svg path { transition: «translate» 1s; }', messages: /"translate" of a shape/v },
        'transforms of an element another rule gives a radius': { code: '.mark { r: 4px; } .mark { transition: «scale» 1s; }', messages: /"scale" of a shape/v },
        'an inferred transition of every property': { code: '.a { transition: «200ms» ease; } .b { transition: «all» 1s; }', messages: [/Name the properties/v, /Name the properties/v] },
        'a size in one branch of if()': { code: '.a { transition: if(media(prefers-reduced-motion: reduce): none; else: «width» 1s, opacity 1s); }' },
        'a size in keyframes': { code: '@keyframes open { from { opacity: 0; «block-size: 0;» } } .a { animation: open 1s; }', messages: /"block-size"/v },
        'transforms in keyframes a shape runs': { code: '@keyframes spin { to { «rotate: 1turn;» } } path { animation: spin 1s infinite; }', messages: /"rotate" of a shape/v },
    },
});
