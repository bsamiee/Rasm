import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-immediately-invoked-function', {
    valid: [
        { name: 'allows generator and async immediately invoked functions', code: `const a = (function* () { yield 1; })(); const response = (async () => await fetch(url))();` },
        { name: 'allows functions passed as arguments rather than invoked immediately', code: `run(() => 1);` },
        { name: 'allows block IIFEs that isolate a using resource scope or early return', code: `const result = (() => { using file = open(); return read(file); })(); const selected = (() => { if (done) return saved; return load(); })();` },
        { name: 'allows function expression IIFEs that bind this or read arguments', code: `const apply = (function () { return this.value; }).call(record); const args = (function () { return Array.from(arguments); })(1, 2);` },
        { name: 'allows block IIFEs inside conditional or nested argument expressions that cannot hoist', code: `const result = ready && (() => { const file = open(); return read(file); })(); const schema = { get name() { return run((() => { const text = read(); return clean(text); })()); } };` },
    ],
    invalid: [
        { name: 'fixes a zero-parameter expression arrow IIFE to its body', code: `const a = (() => 1)();`, output: `const a = 1;`, errors: [{ messageId: 'invoked', line: 1 }] },
        { name: 'reports a statement-position block IIFE without autofixing multi-step statements', code: `const a = (() => { const file = open(); return read(file); })();`, errors: [{ messageId: 'invoked', line: 1 }] },
    ],
});
