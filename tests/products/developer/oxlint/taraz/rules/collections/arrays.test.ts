import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-dedupe-by-index-of', {
    valid: [
        { name: 'ignores a search of another array', code: `const list = [1, 2]; list.filter((each, index) => other.indexOf(each) === index);` },
        { name: 'ignores a search for a value other than the element', code: `const list = [1, 2]; list.filter((each, index) => list.indexOf(wanted) === index);` },
        { name: 'ignores a search by a flag of the candidate', code: `const list = [a, b]; list.filter((row, index) => list.findIndex((other) => other.ready) === index);` },
        { name: 'ignores a search that compares two different keys', code: `const list = [a, b]; list.filter((row, index) => list.findIndex((other) => other.id === row.parent) === index);` },
        { name: 'ignores a filter that keeps the repeated elements', code: `const list = [a, b]; list.filter((row, index, source) => source.findIndex((other) => other.id === row.id) !== index);` },
        { name: 'ignores non-array receivers with filter and indexOf methods', code: `const list = { filter, indexOf }; list.filter((row, index) => list.indexOf(row) === index);` },
    ],
    invalid: [
        { name: 'suggests a Set deduplication for indexOf equality on the same array', code: `const list = [1, 2]; list.filter((each, index) => list.indexOf(each) === index);`, errors: [{ messageId: 'scan', line: 1, suggestions: [{ messageId: 'scan', output: `const list = [1, 2]; [...new Set(list)];` }] }] },
        { name: 'withholds a suggestion that would index the object literal before it', code: `const list = [1, 2], seen = {}\nlist.filter((each, index) => list.indexOf(each) === index);`, errors: [{ messageId: 'scan', line: 2, suggestions: null }] },
        { name: 'suggests a Set after a block without a semicolon', code: `const list = [1, 2];\n{ read(); }\nlist.filter((each, index) => list.indexOf(each) === index);`, errors: [{ messageId: 'scan', line: 3, suggestions: [{ messageId: 'scan', output: `const list = [1, 2];\n{ read(); }\n[...new Set(list)];` }] }] },
        { name: 'reports lastIndexOf deduplication via the filter array parameter', code: `[x, y].filter((each, index, list) => index === list.lastIndexOf(each));`, errors: [{ messageId: 'scan', line: 1, suggestions: null }] },
        { name: 'reports findIndex deduplication comparing the same property', code: `const read = (rows: Row[]) => rows.filter((row, index) => rows.findIndex((candidate) => candidate.id === row.id) === index);`, errors: [{ messageId: 'scan', line: 1, suggestions: null }] },
    ],
});

testRule('no-joined-key', {
    valid: [
        { name: 'ignores a joined string that is no key', code: `const row = \`\${a}/\${b}\`;` },
        { name: 'allows single dynamic part with a fixed prefix', code: `const prefixes = new Set(); prefixes.has(\`prefix-\${name}\`);` },
        { name: 'accepts a prefix concatenated to one value', code: `const keys = new Set(); keys.has('prefix:' + name);` },
        { name: 'accepts a sum that ends in a suffix', code: `const keys = new Set(); keys.has(total + offset + ':');` },
        { name: 'allows lookup against a closed fixed-vocabulary Set', code: `const units = new Set(['kib', 'mbps']); units.has(\`\${first}\${second}\`);` },
        { name: 'accepts a key serialized as JSON', code: `const table = new Map(); table.get(JSON.stringify([kind, member]));` },
        { name: 'ignores a joined value stored in a HashMap', code: `import { HashMap } from 'effect'; HashMap.set(map, key, \`\${a}:\${b}\`);` },
        { name: 'ignores a key passed to a client method', code: `client.getOrInsert(\`\${page}/\${path}\`, value);` },
        { name: 'ignores a Map constructor of another object', code: `const map = new Model.Map(); map.get(\`\${a}:\${b}\`);` },
    ],
    invalid: [
        { name: 'reports a template literal key in Map.get', code: `const table = new Map(); table.get(\`\${a}\\0\${b}\`);`, errors: [{ messageId: 'joined', line: 1 }] },
        { name: 'reports an Array.join key in Map.set', code: `const table = new Map(); table.set([a, b].join(':'), value);`, errors: [{ messageId: 'joined', line: 1 }] },
        { name: 'reports a concatenated string key in Map.get', code: `const table = new Map(); table.get(scope + ':' + name);`, errors: [{ messageId: 'joined', line: 1 }] },
        { name: 'reports a joined key variable passed to HashMap.has', code: `import { HashMap } from 'effect';\nconst key = \`\${name}:\${part}\`;\nHashMap.has(map, key);`, errors: [{ messageId: 'joined', line: 2 }] },
        { name: 'reports a joined element of a Set constructor', code: `new Set([\`\${name}\${part}\`]);`, errors: [{ messageId: 'joined', line: 1 }] },
        { name: 'reports a joined entry key in Map constructor', code: `new Map([[\`\${name}/\${part}\`, value]]);`, errors: [{ messageId: 'joined', line: 1 }] },
        { name: 'reports a held concatenation of a prefix and two values', code: `const table = new Map();\nconst held = 'base:' + scope + name; table.has(held);`, errors: [{ messageId: 'joined', line: 2 }] },
        { name: 'reports a key joined in a piped HashMap.get', code: `import { HashMap, pipe } from 'effect';\npipe(map, HashMap.get([name, part].join()));`, errors: [{ messageId: 'joined', line: 2 }] },
        { name: 'reports a held key passed to a curried HashMap.get', code: `import { HashMap } from 'effect';\nconst key = \`\${name}:\${part}\`;\nHashMap.get(key)(map);`, errors: [{ messageId: 'joined', line: 2 }] },
    ],
});

testRule('no-range-by-last-index', {
    valid: [
        { name: 'allows direct inclusive upper bounds', code: `import { Array } from 'effect'; Array.range(0, n);` },
        { name: 'accepts a known bound above the start', code: `import { Array } from 'effect'; const n = 5; Array.range(0, n - 1);` },
        { name: 'accepts a known bound above a later start', code: `import { Array } from 'effect'; Array.range(2, 7 - 1);` },
        { name: 'accepts the length of a tuple literal', code: `import { Array } from 'effect'; const xs = [a, b] as const; Array.range(0, xs.length - 1);` },
        { name: 'accepts the length of a tuple type with a required element', code: `import { Array } from 'effect'; const walk = (rows: readonly [string, ...string[]]) => Array.range(0, rows.length - 1);` },
        { name: 'allows length minus one guarded by a positive length check', code: `import { Array } from 'effect'; const walk = (rows: readonly string[]) => rows.length > 0 ? Array.range(0, rows.length - 1) : [];` },
    ],
    invalid: [
        { name: 'reports an unguarded n - 1 upper bound', code: `import { Array } from 'effect'; Array.range(0, n - 1);`, errors: [{ messageId: 'range', line: 1, suggestions: null }] },
        { name: 'reports a named range import from effect/Array', code: `import { range } from 'effect/Array'; range(2, finish - 1);`, errors: [{ messageId: 'range', line: 1, suggestions: null }] },
        {
            name: 'suggests array keys for a possibly empty tuple length minus one',
            code: `import { Array } from 'effect';\nconst walk = (rows: readonly [first?: string]) => Array.range(0, rows.length - 1);`,
            errors: [{ messageId: 'range', line: 2, suggestions: [{ messageId: 'range', output: `const walk = (rows: readonly [first?: string]) => [...rows.keys()];` }] }],
        },
        { name: 'reports a known bound equal to the start', code: `import { Array } from 'effect';\nArray.range(2, 2 - 1);`, errors: [{ messageId: 'range', line: 2, suggestions: null }] },
    ],
});
