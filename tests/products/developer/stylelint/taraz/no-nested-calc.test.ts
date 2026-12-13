import { harness } from '#/harness';

// --- [OPERATIONS] ----------------------------------------------------------------------

const message = (outer: string) => `Unexpected calc() inside ${outer}(); math functions take calc sums directly (taraz/no-nested-calc)`;

// --- [COMPOSITION] ---------------------------------------------------------------------

harness.createTestRule({ ruleName: 'taraz/no-nested-calc', computeEditInfo: true })({
    description: 'removes calc wrappers without changing argument and fix boundaries',
    config: true,
    accept: [
        { code: '.a{width: calc(1px + (2px * 3));}' },
        { code: '.a{width: min((var(--terms)), 10px);}' },
        { code: '.a{width: calc(var(--width, calc(3px)));}' },
        { code: '.a{width: calc-size(auto, size + 1px);}' },
    ],
    reject: [
        {
            code: '.a{width: min(calc(var(--terms)), 10px);}',
            fixed: '.a{width: min((var(--terms)), 10px);}',
            message: message('min'),
            line: 1,
            column: 15,
            endLine: 1,
            endColumn: 33,
            fix: { range: [14, 18], text: '' },
        },
        {
            code: '.a{width: min(calc(1px)/*keep*/, calc(2px + calc(3px)));}',
            fixed: '.a{width: min(1px/*keep*/, 2px + (3px));}',
            warnings: [
                { message: message('min'), line: 1, column: 15, endLine: 1, endColumn: 24, fix: { range: [14, 23], text: '1px' } },
                { message: message('min'), line: 1, column: 34, endLine: 1, endColumn: 55 },
                { message: message('calc'), line: 1, column: 45, endLine: 1, endColumn: 54 },
            ],
        },
        {
            code: '.a{width: max(1px, calc(5px),\n/* stylelint-disable-next-line taraz/no-nested-calc */\ncalc(6px));}',
            fixed: '.a{width: max(1px, 5px,\n/* stylelint-disable-next-line taraz/no-nested-calc */\ncalc(6px));}',
            message: message('max'),
            line: 1,
            column: 20,
            endLine: 1,
            endColumn: 29,
            fix: { range: [19, 28], text: '5px' },
        },
        {
            code: '.a{width: calc-size(auto, (calc(size + 1px)));}',
            fixed: '.a{width: calc-size(auto, (size + 1px));}',
            message: message('calc-size'),
            line: 1,
            column: 28,
            endLine: 1,
            endColumn: 44,
            fix: { range: [27, 43], text: 'size + 1px' },
        },
        {
            code: String.raw`@media (width < max(3px, ca\6c c(100px))) {.a{color: red}}`,
            fixed: '@media (width < max(3px, 100px)) {.a{color: red}}',
            message: message('max'),
            line: 1,
            column: 26,
            endLine: 1,
            endColumn: 40,
            fix: { range: [25, 39], text: '100px' },
        },
    ],
});
