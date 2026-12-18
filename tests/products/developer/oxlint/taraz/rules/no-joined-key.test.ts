import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-joined-key', {
    valid: [
        { name: 'allows joined strings not used as collection keys', code: `const row = \`\${a}/\${b}\`; write([field, data].join('\\0'));` },
        { name: 'allows single dynamic part with a fixed prefix', code: `const prefixes = new Set(); prefixes.has(\`prefix-\${name}\`);` },
        { name: 'allows lookup against a closed fixed-vocabulary Set', code: `const units = new Set(['kib', 'mbps']); units.has(\`\${first}\${second}\`);` },
        { name: 'allows JSON-serialized keys and HashMap values', code: `import { HashMap } from 'effect'; const table = new Map(); table.get(JSON.stringify([kind, member])); HashMap.set(map, key, \`\${a}:\${b}\`);` },
        { name: 'ignores shadowed Map constructors', code: `function f(Map) { const table = new Map(); return table.get(\`\${a}:\${b}\`); }` },
    ],
    invalid: [
        { name: 'reports a template literal key in Map.get', code: `const table = new Map(); table.get(\`\${a}\\0\${b}\`);`, errors: [{ messageId: 'joined', line: 1 }] },
        { name: 'reports an Array.join key in Map.set', code: `const table = new Map(); table.set([a, b].join(':'), value);`, errors: [{ messageId: 'joined', line: 1 }] },
        { name: 'reports a concatenated string key in Map.get', code: `const table = new Map(); table.get(scope + ':' + name);`, errors: [{ messageId: 'joined', line: 1 }] },
        { name: 'reports a joined key variable passed to HashMap.has', code: `import { HashMap } from 'effect';\nconst key = \`\${name}:\${part}\`;\nHashMap.has(map, key);`, errors: [{ messageId: 'joined', line: 2 }] },
        { name: 'reports joined keys passed to Set and Map constructors', code: `new Set([\`\${name}\${part}\`]);`, errors: [{ messageId: 'joined', line: 1 }] },
        { name: 'reports a joined entry key in Map constructor', code: `new Map([[\`\${name}/\${part}\`, value]]);`, errors: [{ messageId: 'joined', line: 1 }] },
    ],
});
