import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('binding-case', {
    valid: [
        { name: 'allows standard casing per declaration kind', code: `type ItemRow = { id: string }; const MAX_DEPTH = 3; const Item = make(); const read = (fileName) => fileName; export { MAX_DEPTH, Item, read };` },
        { name: 'ignores imported, ambient, and shorthand bindings', code: `import { some_name } from 'x'; declare const HOST_VALUE: string; const { CLAUDE_SESSION } = process.env; const build = (Key) => ({ Key }); export { some_name, HOST_VALUE, build };` },
        { name: 'allows underscore, dollar, and private member casing', code: `const _ = 1; const $state = 2; const read = () => { const default_ = 3; return default_; }; class A { #Message = 1; #count = 2; }` },
    ],
    invalid: [
        { name: 'fixes a snake_case type alias to PascalCase', code: `type item_row = { id: string };`, output: `type ItemRow = { id: string };`, errors: [{ messageId: 'cased', line: 1 }] },
        { name: 'reports an exported UPPER_SNAKE_CASE function without renaming it', code: `const RENDER = (name) => name; export { RENDER };`, errors: [{ messageId: 'cased', line: 1 }] },
        { name: 'fixes an UPPER_SNAKE_CASE local variable to camelCase', code: `const read = () => { const FILE_NAME = 1; return FILE_NAME; };`, output: `const read = () => { const fileName = 1; return fileName; };`, errors: [{ messageId: 'cased', line: 1 }] },
        { name: 'reports a snake_case private class field', code: `class A { #raw_value = 1; }`, errors: [{ messageId: 'cased', line: 1 }] },
        { name: 'skips autofix when the renamed identifier collides in scope', code: `const run = (file_name) => { const fileName = 1; return [file_name, fileName]; };`, errors: [{ messageId: 'cased', line: 1 }] },
    ],
});
