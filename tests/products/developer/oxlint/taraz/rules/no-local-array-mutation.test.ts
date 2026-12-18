import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-local-array-mutation', {
    valid: [
        { name: 'allows mutating parameter arrays and external property arrays', code: `const register = (deps: string[]) => { deps.push('a'); }; config.configFileDependencies.push('b');` },
        { name: 'allows mutator method names on non-array local objects', code: `const seq = makeHostSeq(); seq.push(1); const stack = new Stack(); stack.pop();` },
        { name: 'allows non-mutating Array transforms and ES2023 copying methods', code: `import { Array } from 'effect'; const xs = [3, 1, 2]; const a = Array.sort(xs, order); const b = xs.toSorted(); const c = xs.toReversed();` },
        {
            name: 'allows mutator calls on shadowed Array, non-array Option.map, string slice, and Array.fromIterable',
            code: `import { Array as EffectArray, Option } from 'effect'; const mapped = Option.map(input, (x) => x); mapped.push(1); const open = (Array, source) => { const a = Array.from(input); const b = source.map(f); a.push(1); b.push(1); }; const nativeSlice = text.slice(0); nativeSlice.fill(0); const xs = EffectArray.fromIterable(external); xs.reverse();`,
        },
        { name: 'allows non-index property writes and reading array elements as destructuring keys', code: `const data = [1, 2]; data[metadata] = marker; ({ [data[0]]: entry.value } = values);` },
        { name: 'allows mutating a reducer accumulator that was reassigned to an external array', code: `const rows = [1].reduce((out, n) => { out = external; out.push(n); return out; }, []);` },
    ],
    invalid: [
        {
            name: 'reports mutating methods on a local array literal',
            code: `const xs: number[] = [];\nxs.push(1);\nxs.splice(0, 1);\nxs.sort();`,
            errors: [
                { messageId: 'mutation', line: 2 },
                { messageId: 'mutation', line: 3 },
                { messageId: 'mutation', line: 4 },
            ],
        },
        {
            name: 'reports mutating arrays built via new Array, Array.from, spread, slice, and Effect Array.copy',
            code: `import { Array as EffectArray } from 'effect';\nconst ys = new Array<number>();\nys.push(2);\nconst fromArr = Array.from(src);\nfromArr.push(1);\nconst spreadArr = [...src];\nspreadArr.sort();\nconst slicedArr = spreadArr.slice();\nslicedArr.reverse();\nconst copy = EffectArray.copy(src);\ncopy.reverse();`,
            errors: [
                { messageId: 'mutation', line: 3 },
                { messageId: 'mutation', line: 5 },
                { messageId: 'mutation', line: 7 },
                { messageId: 'mutation', line: 9 },
                { messageId: 'mutation', line: 11 },
            ],
        },
        { name: 'reports mutating a local array derived by mapping a readonly array parameter', code: `export const use = (items: readonly number[]) => { const copy = items.map(f); copy.reverse(); };`, errors: [{ messageId: 'mutation', line: 1 }] },
        { name: 'reports mutating a local array via computed mutator method name', code: `const rows = Array.from(values);\nconst append = 'push'; rows[append](5);`, errors: [{ messageId: 'mutation', line: 2 }] },
        { name: 'reports mutating an array-literal seed accumulator inside reduce', code: `const rows = [1].reduce((out, n) => {\nout.push(n);\nreturn out;\n}, []);`, errors: [{ messageId: 'mutation', line: 2 }] },
        {
            name: 'reports indexed slot updates and length truncation on a local array',
            code: `const rows = [0];\nconst index = 0; rows[index]++;\nrows.length = 0;`,
            errors: [
                { messageId: 'indexed', line: 2 },
                { messageId: 'indexed', line: 3 },
            ],
        },
        { name: 'reports destructuring assignments targeting local array slots', code: `const rows = [1, 2];\n[rows[0], { content: rows[1] }] = [9, { content: 8 }];`, errors: [{ messageId: 'indexed', line: 2 }] },
    ],
});
