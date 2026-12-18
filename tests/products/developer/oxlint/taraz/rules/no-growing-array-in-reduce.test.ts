import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-growing-array-in-reduce', {
    valid: [
        { name: 'allows string concat accumulators', code: `import { Array } from 'effect'; Array.reduce(rows, '', (s, x) => s.concat(x));` },
        { name: 'allows bounded sliding windows sliced after appending', code: `const last = [1, 2].reduce((acc, item) => acc.concat(item).slice(-2), []);` },
        { name: 'allows reductions that reset the accumulator on a branch', code: `const rows = [1, 2]; rows.reduce((acc, row) => row > 0 ? [...acc, row] : [], []);` },
        { name: 'allows Chunk concat reducers, single-batch combineAll, and binary combine', code: `import { Array, Chunk, Struct } from 'effect'; Struct.makeReducer({ rows: Chunk.makeReducerConcat() }).combineAll(input); Array.makeReducerConcat().combineAll([one]); Array.makeReducerConcat().combine(batch, other);` },
        {
            name: 'ignores accumulators that escape or carry an extra spread override',
            code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => ({ kept: [...kept, row], ...override })); Array.reduce(rows, { kept: [] }, (state, row) => ({ kept: [...state.kept, row], previous: state.kept }));`,
        },
    ],
    invalid: [
        { name: 'reports Array.reduce growing an array with concat', code: `import { Array } from 'effect'; Array.reduce(rows, [], (xs, row) => xs.concat(row));`, errors: [{ messageId: 'growing', line: 1 }] },
        { name: 'reports native reduce growing an array with spread', code: `const rows = Array.from(values); rows.reduce((acc, row) => [...acc, row], []);`, errors: [{ messageId: 'growing', line: 1 }] },
        { name: 'reports a record field grown by spread in Array.reduce', code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => ({ ...state, kept: [...state.kept, row] }));`, errors: [{ messageId: 'growing', line: 1 }] },
        {
            name: 'reports a destructured field grown inside Effect.reduce and Option.match',
            code: `import { Effect, Option } from 'effect'; Effect.reduce(rows, () => ({ kept: [] }), ({ kept }, row) => Option.match(read(row), { onNone: () => Effect.succeed({ kept }), onSome: (value) => Effect.map(expand(value), (one) => ({ kept: [...kept, one] })) }));`,
            errors: [{ messageId: 'growing', line: 1 }],
        },
        { name: 'reports combineAll on a Struct reducer containing Array.makeReducerConcat', code: `import { Array, Number, Struct } from 'effect';\nconst row = Struct.makeReducer({ matches: Array.makeReducerConcat(), count: Number.ReducerSum });\nrow.combineAll(rows);`, errors: [{ messageId: 'concat', line: 3 }] },
        { name: 'reports direct combineAll on Array.makeReducerConcat', code: `import { Array } from 'effect'; Array.makeReducerConcat().combineAll(batches);`, errors: [{ messageId: 'concat', line: 1 }] },
    ],
});
