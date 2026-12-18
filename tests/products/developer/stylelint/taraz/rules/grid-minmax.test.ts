import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('grid-minmax', {
    accept: {
        'bounded minmax and fit-content tracks': '.grid { grid-template-columns: minmax(0, 1fr) fit-content(1fr); }',
        'named grid line containing fr': '.grid { grid-template-columns: [col-1fr] minmax(0, 1fr); }',
        'auto-fit with min(100%, ...) floor': '.grid { grid-template-columns: repeat(auto-fit, minmax(min(100%, 240px), 1fr)); }',
        'runtime-dependent length-percentage floor': '.a{grid-template-columns: repeat(auto-fit, minmax(calc(200px + 10%), 1fr));}',
        'flex dimension inside a custom function argument': '.grid { grid-template-columns: --tracks(1fr); }',
    },
    reject: {
        'multiple bare fr tracks': { code: '.grid { grid-template-columns: «1fr» «2fr»; }', messages: [/"1fr" outside minmax\(\)/v, /"2fr" outside minmax\(\)/v], fixed: '.grid { grid-template-columns: minmax(0, 1fr) minmax(0, 2fr); }' },
        'bare fr inside repeat() and if()': { code: '.grid { grid-template-columns: if(style(--dense: 1): repeat(2, «1fr»); else: minmax(0, 1fr)); }', fixed: '.grid { grid-template-columns: if(style(--dense: 1): repeat(2, minmax(0, 1fr)); else: minmax(0, 1fr)); }' },
        'both shorthand axes in source order': { code: '.grid { grid-template: «1fr» / «2fr»; }', fixed: '.grid { grid-template: minmax(0, 1fr) / minmax(0, 2fr); }' },
        'unbounded fixed minimum inside auto-fill repeat': { code: '.grid { grid-template-columns: repeat(auto-fill, «minmax(240px, 1fr)»); }', messages: /fixed minimum in "minmax\(240px, 1fr\)"/v, fixed: '.grid { grid-template-columns: repeat(auto-fill, minmax(min(100%, 240px), 1fr)); }' },
        'fixed fallback of a variable minimum': { code: '.a{grid-template-columns: repeat(auto-fit, minmax(var(--floor, «240px»), 1fr));}', fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(var(--floor, min(100%, 240px)), 1fr));}' },
        'fixed minimum inside an if() branch': { code: '.a{grid-template-columns: repeat(auto-fit, minmax(if(style(--x): «240px»; else: 20%), 1fr));}', fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(if(style(--x): min(100%, 240px); else: 20%), 1fr));}' },
        'evaluable calc() length floor preserving formula': { code: '.a{grid-template-columns: repeat(auto-fit, «minmax(calc(250px + 2px), 1fr)»);}', fixed: '.a{grid-template-columns: repeat(auto-fit, minmax(min(100%, calc(250px + 2px)), 1fr));}' },
    },
});

testRule('grid-minmax', {
    setting: [true, { axes: ['columns'], ignoreSelectors: ['.legacy'] }],
    accept: { 'row track excluded when axes only includes columns': '.grid { grid-auto-rows: 1fr; }', 'shorthand fallback retains row exclusion': '.grid { grid-template: var(--tracks, 1fr / minmax(0, 1fr)); }', 'selector matched by ignoreSelectors': '.legacy { grid-template-columns: 1fr; }' },
    reject: {
        'column axis inside each shorthand if() branch': { code: '.grid { grid-template: if(style(--dense: 1): 1fr / «2fr»; else: 3fr / «4fr»); }', fixed: '.grid { grid-template: if(style(--dense: 1): 1fr / minmax(0, 2fr); else: 3fr / minmax(0, 4fr)); }' },
        'column axis inside a shorthand var() fallback': { code: '.grid { grid-template: var(--tracks, 1fr / «2fr»); }', fixed: '.grid { grid-template: var(--tracks, 1fr / minmax(0, 2fr)); }' },
    },
});
