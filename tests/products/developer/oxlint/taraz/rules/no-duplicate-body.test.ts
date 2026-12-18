import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-duplicate-body', {
    valid: [
        { name: 'distinguishes different parameter order or property keys', code: `const left = (x, y) => x - y; const right = (a, b) => b - a; const first = (n) => ({ n }); const second = (m) => ({ m });` },
        { name: 'distinguishes parameter types, defaults, and async modifiers', code: `const left = (x: string) => x.slice(2); const right = (y: string[]) => y.slice(2); const a = async (n) => read(n); const b = (n) => read(n);` },
        { name: 'distinguishes different ASTs with identical token sequences', code: `function first(x) { if (x) return\nvalue(x); } function second(y) { if (y) return value(y); }` },
        {
            name: 'ignores public class methods, overloaded functions, eval, and trivial empty bodies',
            code: `class A { open() { return this.read(1); } start() { return this.read(1); } } function first(s: string): string; function first(s: unknown) { return String(s).trim(); } function second(s: number): string; function second(s: unknown) { return String(s).trim(); } function a(n) { return eval('n + 1'); } function b(k) { return eval('n + 1'); } const emptyA = () => []; const emptyB = () => [];`,
        },
    ],
    invalid: [
        { name: 'reports an arrow function and declaration with alpha-equivalent bodies', code: `const scale = (n: number) => n * 2;\nfunction double(value: number) { return value * 2; }`, errors: [{ messageId: 'duplicate', line: 2 }] },
        { name: 'reports identical nested callback computations under renamed locals', code: `const project = (rows) => rows.map((row) => row.cost * 2);\nconst total = (items) => items.map((item) => item.cost * 2);`, errors: [{ messageId: 'duplicate', line: 2 }] },
        { name: 'reports renamed destructured bindings with matching property keys', code: `const left = ({ value: n = 1 }) => ({ cost: n * 2 });\nconst right = ({ value: m = 1 }) => ({ cost: m * 2 });`, errors: [{ messageId: 'duplicate', line: 2 }] },
        { name: 'reports duplicate private and ES-private methods on the same class', code: `class A {\n#lower(s) { return s.trim().toLowerCase(); }\nprivate normalize(text) { return text.trim().toLowerCase(); }\n}`, errors: [{ messageId: 'duplicate', line: 3 }] },
    ],
});
