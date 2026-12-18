import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-dedupe-by-index-of', {
    valid: [
        { name: 'allows searching a different array', code: `const list = [1, 2]; list.filter((each, index) => other.indexOf(each) === index);` },
        { name: 'allows searching for an unrelated key or non-matching equality', code: `const list = [a, b]; list.filter((row, index) => list.findIndex((other) => other.id === row.parent) === index); list.filter((row, index, source) => source.findIndex((other) => other.id === row.id) !== index);` },
        { name: 'ignores non-array receivers with filter and indexOf methods', code: `const list = { filter, indexOf }; list.filter((row, index) => list.indexOf(row) === index);` },
    ],
    invalid: [
        { name: 'suggests a Set deduplication for indexOf equality on the same array', code: `const list = [1, 2]; list.filter((each, index) => list.indexOf(each) === index);`, errors: [{ messageId: 'scan', line: 1, suggestions: [{ messageId: 'scan', output: `const list = [1, 2]; [...new Set(list)];` }] }] },
        { name: 'reports lastIndexOf deduplication via the filter array parameter', code: `[x, y].filter((each, index, list) => index === list.lastIndexOf(each));`, errors: [{ messageId: 'scan', line: 1 }] },
        { name: 'reports findIndex deduplication comparing the same property', code: `const read = (rows: Row[]) => rows.filter((row, index) => rows.findIndex((candidate) => candidate.id === row.id) === index);`, errors: [{ messageId: 'scan', line: 1 }] },
    ],
});
