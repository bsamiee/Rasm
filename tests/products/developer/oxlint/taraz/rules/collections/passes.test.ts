import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-growing-array-in-reduce', {
    valid: [
        { name: 'allows string concat accumulators', code: `import { Array } from 'effect'; Array.reduce(rows, '', (s, x) => s.concat(x));` },
        { name: 'accepts a native reducer that joins a string', code: `const text = ['x', 'y'].reduce((s, item) => s.concat(item), '');` },
        { name: 'accepts a field that holds the last row', code: `import { Array } from 'effect'; Array.reduce(rows, { current: [], previous: [] }, (state, row) => ({ current: [row], previous: [...state.current, row] }));` },
        { name: 'allows bounded sliding windows sliced after appending', code: `const last = [1, 2].reduce((acc, item) => acc.concat(item).slice(-2), []);` },
        { name: 'accepts a field sliced after appending', code: `import { Array } from 'effect'; Array.reduce(rows, { recent: [] }, ({ recent }, row) => ({ recent: [...recent, row].slice(-4) }));` },
        { name: 'accepts a field a later spread can replace', code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => ({ kept: [...kept, row], ...override }));` },
        { name: 'accepts a copy that appends nothing', code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => ({ kept: [...kept] }));` },
        { name: 'accepts a destructured field the callback empties', code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => { kept.length = 0; return { kept: [...kept, row] }; });` },
        { name: 'accepts a field of state the callback empties', code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => { state.kept.length = 0; return { kept: [...state.kept, row] }; });` },
        { name: 'accepts a nested parameter that shadows the state', code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => ({ kept: ask((state) => [...state.kept, row]) }));` },
        { name: 'accepts state passed to another function', code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => { save({ kept }); return { kept: [...kept, row] }; });` },
        { name: 'accepts state kept under a second field', code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => ({ kept: [...state.kept, row], previous: state.kept }));` },
        { name: 'accepts state read through an optional chain', code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => ({ kept: [...state?.kept, row] }));` },
        { name: 'allows reductions that reset the accumulator on a branch', code: `const rows = [1, 2]; rows.reduce((acc, row) => row > 0 ? [...acc, row] : [], []);` },
        { name: 'leaves a native reducer that spreads its whole accumulator to the native rule', code: `const rows = [1, 2]; rows.reduce((acc, row) => [...acc, row], []);` },
        { name: 'accepts a struct reducer of numbers', code: `import { Number, Struct } from 'effect'; Struct.makeReducer({ count: Number.ReducerSum }).combineAll(rows);` },
        { name: 'accepts a struct reducer of chunks', code: `import { Chunk, Struct } from 'effect'; Struct.makeReducer({ rows: Chunk.makeReducerConcat() }).combineAll(input);` },
        { name: 'accepts a struct reducer a later spread can replace', code: `import { Array, Struct } from 'effect'; Struct.makeReducer({ rows: Array.makeReducerConcat(), ...override }).combineAll(input);` },
        { name: 'accepts combineAll over one batch', code: `import { Array } from 'effect'; Array.makeReducerConcat().combineAll([one]);` },
        { name: 'accepts a combine of two batches', code: `import { Array } from 'effect'; Array.makeReducerConcat().combine(batch, other);` },
    ],
    invalid: [
        { name: 'reports a native reducer growing an array with concat', code: `const rows = [1, 2]; rows.reduceRight((xs, x) => xs.concat(x), []);`, errors: [{ messageId: 'growing', line: 1 }] },
        { name: 'reports Array.reduce growing an array with concat', code: `import { Array } from 'effect'; Array.reduce(rows, [], (xs, row) => xs.concat(row));`, errors: [{ messageId: 'growing', line: 1 }] },
        { name: 'reports a native reducer growing a field with spread', code: `const rows = Array.from(values); rows.reduce((acc, row) => ({ kept: [...acc.kept, row] }), { kept: [] });`, errors: [{ messageId: 'growing', line: 1 }] },
        { name: 'reports a record field grown by spread in Array.reduce', code: `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => ({ ...state, kept: [...state.kept, row] }));`, errors: [{ messageId: 'growing', line: 1 }] },
        {
            name: 'reports a destructured field grown inside Effect.reduce and Option.match',
            code: `import { Effect, Option } from 'effect'; Effect.reduce(rows, () => ({ kept: [] }), ({ kept }, row) => Option.match(read(row), { onNone: () => Effect.succeed({ kept }), onSome: (value) => Effect.map(expand(value), (one) => ({ kept: [...kept, one] })) }));`,
            errors: [{ messageId: 'growing', line: 1 }],
        },
        { name: 'reports combineAll on a Struct reducer containing Array.makeReducerConcat', code: `import { Array, Number, Struct } from 'effect';\nconst row = Struct.makeReducer({ matches: Array.makeReducerConcat(), count: Number.ReducerSum });\nrow.combineAll(rows);`, errors: [{ messageId: 'concat', line: 3 }] },
        { name: 'reports direct combineAll on Array.makeReducerConcat', code: `import { Array } from 'effect'; Array.makeReducerConcat().combineAll(batches);`, errors: [{ messageId: 'concat', line: 1 }] },
        { name: 'reports a piped reducer that appends on a branch', code: `import { Array } from 'effect'; rows.pipe(Array.reduce([], (xs, row) => keep(row) ? xs.concat(row) : xs));`, errors: [{ messageId: 'growing', line: 1 }] },
        { name: 'reports a spread that appends on a branch', code: `import { Array } from 'effect';\nArray.reduce(rows, [], (acc, row) => keep(row) ? [...acc, row] : acc);`, errors: [{ messageId: 'growing', line: 2 }] },
        { name: 'reports a field that spreads many values of a row', code: `import { Array } from 'effect';\nArray.reduce(rows, { kept: [] }, (state, row) => ({ kept: [...state.kept, ...row.values] }));`, errors: [{ messageId: 'growing', line: 2 }] },
        { name: 'reports a curried reducer that prepends to a renamed field', code: `import { Array } from 'effect';\nArray.reduce({ kept: [] }, ({ kept: earlier }, row) => ({ kept: [row, ...earlier] }))(rows);`, errors: [{ messageId: 'growing', line: 2 }] },
        { name: 'reports a reducer passed to pipe', code: `import { Array, pipe } from 'effect';\npipe(rows, Array.reduce({ kept: [] }, ({ kept }, row) => ({ kept: [row, ...kept] })));`, errors: [{ messageId: 'growing', line: 2 }] },
        {
            name: 'reports a field grown in a piped Effect.map',
            code: `import { Effect, Option } from 'effect';\nEffect.reduce(rows, () => ({ kept: [] }), ({ kept }, row) => Option.match(read(row), { onNone: () => Effect.succeed({ kept }), onSome: (value) => expand(value).pipe(Effect.map((one) => ({ kept: [...kept, one] }))) }));`,
            errors: [{ messageId: 'growing', line: 2 }],
        },
        { name: 'reports an array grown in Effect.succeed', code: `import { Effect } from 'effect';\nEffect.reduce(rows, () => [], (kept, row) => Effect.succeed([...kept, row]));`, errors: [{ messageId: 'growing', line: 2 }] },
        { name: 'reports a readonly concat reducer nested in two structs', code: `import { Array, Struct } from 'effect';\nStruct.makeReducer({ payload: Struct.makeReducer({ matches: Array.getReadonlyReducerConcat() }) }).combineAll(rows);`, errors: [{ messageId: 'concat', line: 2 }] },
    ],
});

testRule('no-two-pass-array', {
    valid: [
        { name: 'accepts the first elements of a sorted array', code: `import { Array } from 'effect'; Array.take(Array.sort(list, order), 2);` },
        { name: 'accepts the first elements of a piped sort', code: `import { Array, pipe } from 'effect'; pipe(xs, Array.sort(order), Array.take(2));` },
        { name: 'accepts a variable index into a sorted copy', code: `[a, b].toSorted(order)[index];` },
        { name: 'ignores a method of a sorted copy read by name', code: `[3, 1].toSorted()['head'];` },
        { name: 'ignores a key that is no canonical index', code: `const values = [3, 1]; values.toSorted()['00'];` },
        { name: 'ignores a toSorted method of another object', code: `const cache = { toSorted: render }; cache.toSorted()[0];` },
        { name: 'ignores an at method of another object', code: `import { Array } from 'effect'; helper.at(Array.sort(list, order), 0);` },
        { name: 'allows in-place sort when the mutated array is kept', code: `const list = [3, 1]; const first = list.sort()[0]; save(list, first);` },
        { name: 'accepts an Option projection collected with getSomes', code: `import { Array } from 'effect'; Array.getSomes(xs.map(read));` },
        { name: 'accepts a Result mapper that keeps its failure', code: `import { Array, Result } from 'effect'; Array.filterMap(xs, (x) => Result.fromOption(read(x), () => x));` },
        { name: 'accepts Math.max over a tuple', code: `const bounds = [1, 2] as const; Math.max(...bounds);` },
        { name: 'accepts Math.min over a mapped literal', code: `Math.min(...[1, 2].map(Number));` },
    ],
    invalid: [
        { name: 'reports Array.head over curried Array.sort', code: `import { Array } from 'effect'; Array.head(Array.sort(order)(values));`, errors: [{ messageId: 'sorted', line: 1 }] },
        { name: 'reports pipe into Array.sortBy and Array.last', code: `import { Array, pipe } from 'effect'; pipe(list, Array.sortBy(order), Array.last);`, errors: [{ messageId: 'sorted', line: 1 }] },
        { name: 'reports the last element of a native sorted copy', code: `[a, b].toSorted(order).at(-1);`, errors: [{ messageId: 'sorted', line: 1 }] },
        {
            name: 'fixes an Option turned into a Result only for filterMap to drop',
            code: `import { Array, Function, Option, Result } from 'effect';\nconst found = Array.filterMap(rows, (row) => Result.fromOption(Option.fromUndefinedOr(row.id), Function.constVoid));`,
            output: `import { Array, Option } from 'effect';\nconst found = Array.getSomes(Array.map(rows, (row) => Option.fromUndefinedOr(row.id)));`,
            errors: [{ messageId: 'unboxed', line: 2 }],
        },
        { name: 'fixes Array.getSuccesses(Array.map(...)) to Array.filterMap', code: `import { Array } from 'effect';\nArray.getSuccesses(Array.map(xs, read));`, output: `import { Array } from 'effect';\nArray.filterMap(xs, read);`, errors: [{ messageId: 'resultPass', line: 2 }] },
        { name: 'reports spreading an unbounded array into Math.max', code: `Math.max(...numbers);`, errors: [{ messageId: 'extreme', line: 1 }] },
        { name: 'reports the first element of a native sorted copy', code: `[a, b].toSorted(order)[0];`, errors: [{ messageId: 'sorted', line: 1 }] },
        { name: 'reports the first element read by a string key', code: `const values = [3, 1];\nvalues.toSorted()['0'];`, errors: [{ messageId: 'sorted', line: 2 }] },
        { name: 'reports Array.head over a sort taking its array first', code: `import { Array } from 'effect';\nArray.head(Array.sort(list, order));`, errors: [{ messageId: 'sorted', line: 2 }] },
        { name: 'reports the first element of an asserted sort', code: `import { Array } from 'effect';\n(Array.sort(list, order) as readonly Item[])[0];`, errors: [{ messageId: 'sorted', line: 2 }] },
        { name: 'reports the last element of a piped sort', code: `import { Array, pipe } from 'effect';\npipe(list, Array.sort(order)).at(-1);`, errors: [{ messageId: 'sorted', line: 2 }] },
        { name: 'reports Math.min of globalThis over a spread and a value', code: `globalThis.Math.min(0, ...numbers);`, errors: [{ messageId: 'extreme', line: 1 }] },
        { name: 'reports Math.max over a spread literal that spreads an array', code: `Math.max(...[0, ...numbers]);`, errors: [{ messageId: 'extreme', line: 1 }] },
    ],
});

testRule('no-rebuilt-record', {
    valid: [{ name: 'allows rebuilding entries when keys change', code: `import { Record } from 'effect'; Record.fromEntries(Record.toEntries(rows).map(([key, value]) => [key.trim(), value]));` }],
    invalid: [
        {
            name: 'imports Record by name beside a grouped Effect import',
            code: `import { HttpClient } from 'effect/http';\nHttpClient.get(url);\nconst sizes = Object.fromEntries(Object.entries(rows).map(([key, value]) => [key, value.length]));`,
            output: `import { Record } from 'effect';\nimport { HttpClient } from 'effect/http';\nHttpClient.get(url);\nconst sizes = Record.map(rows, (value) => value.length);`,
            errors: [{ messageId: 'rebuilt', line: 3 }],
        },
        {
            name: 'fixes Record.fromEntries over unchanged keys without key parameter',
            code: `import { Record } from 'effect';\nconst sizes = Record.fromEntries(Record.toEntries(rows).map(([key, value]) => [key, value.length] as const));`,
            output: `import { Record } from 'effect';\nconst sizes = Record.map(rows, (value) => value.length);`,
            errors: [{ messageId: 'rebuilt', line: 2 }],
        },
        {
            name: 'fixes Object.fromEntries over unchanged keys keeping key parameter when read',
            code: `import { Record } from 'effect';\nconst names = Record.keys(rows);\nconst labels = Object.fromEntries(Object.entries(rows).map(([key, value]) => [key, key + value]));`,
            output: `import { Record } from 'effect';\nconst names = Record.keys(rows);\nconst labels = Record.map(rows, (value, key) => key + value);`,
            errors: [{ messageId: 'rebuilt', line: 3 }],
        },
        {
            name: 'fixes Record.fromEntries over Array.map of the entries',
            code: `import { Array, Record } from 'effect';\nconst sizes = Record.fromEntries(Array.map(Record.toEntries(rows), ([key, value]) => [key, value.length]));`,
            output: `import { Record } from 'effect';\nconst sizes = Record.map(rows, (value) => value.length);`,
            errors: [{ messageId: 'rebuilt', line: 2 }],
        },
    ],
});
