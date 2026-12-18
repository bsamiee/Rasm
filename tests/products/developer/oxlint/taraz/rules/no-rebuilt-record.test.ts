import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-rebuilt-record', {
    valid: [
        { name: 'allows rebuilding entries when keys change', code: `import { Record } from 'effect'; Record.fromEntries(Record.toEntries(rows).map(([key, value]) => [key.trim(), value]));` },
        { name: 'ignores Object.fromEntries when effect is not imported', code: `Object.fromEntries(Object.entries(rows).map(([key, value]) => [key, value + 1]));` },
    ],
    invalid: [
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
    ],
});
