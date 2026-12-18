import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-two-pass-array', {
    valid: [
        { name: 'allows reading multiple elements or a dynamic index after sorting', code: `import { Array } from 'effect'; const a = Array.take(Array.sort(list, order), 2); const b = list.toSorted()[index];` },
        { name: 'allows single-pass getSomes, filterMap, and lazy iterator map', code: `import { Array, pipe } from 'effect'; const a = Array.getSomes(xs); const b = pipe(xs, Array.filter(keep), Array.getSomes); const c = Array.getSomes(Iterator.from(rows).map(read));` },
        { name: 'allows in-place sort when the mutated array is kept', code: `const list = [3, 1]; const first = list.sort()[0]; save(list, first);` },
        { name: 'ignores non-canonical numeric keys and non-array toSorted', code: `const values = [3, 1]; values.toSorted()['00']; const cache = { toSorted: render }; cache.toSorted()[0];` },
        { name: 'allows fixed tuple spreads into Math.max and shadowed Math', code: `const bounds = [1, 2] as const; Math.max(...bounds); function read(Math) { return Math.max(...unknown); }` },
    ],
    invalid: [
        { name: 'reports Array.head over curried Array.sort', code: `import { Array } from 'effect'; Array.head(Array.sort(order)(values));`, errors: [{ messageId: 'sorted', line: 1 }] },
        { name: 'reports pipe into Array.sortBy and Array.last', code: `import { Array, pipe } from 'effect'; pipe(list, Array.sortBy(order), Array.last);`, errors: [{ messageId: 'sorted', line: 1 }] },
        { name: 'reports native toSorted indexed at 0 or at(-1)', code: `[a, b].toSorted(order).at(-1);`, errors: [{ messageId: 'sorted', line: 1 }] },
        { name: 'reports Array.map piped into Array.getSomes', code: `import { Array, pipe } from 'effect'; pipe(xs, Array.map(read), Array.getSomes);`, errors: [{ messageId: 'twoPass', line: 1 }] },
        { name: 'fixes Array.getSuccesses(Array.map(...)) to Array.filterMap', code: `import { Array } from 'effect';\nArray.getSuccesses(Array.map(xs, read));`, output: `import { Array } from 'effect';\nArray.filterMap(xs, read);`, errors: [{ messageId: 'resultPass', line: 2 }] },
        { name: 'reports spreading an unbounded array into Math.max', code: `Math.max(...numbers);`, errors: [{ messageId: 'extreme', line: 1 }] },
    ],
});
