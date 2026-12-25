import premierepro from '@adobe/eslint-plugin-premierepro';
import e18e from '@e18e/eslint-plugin';
import playwright from 'eslint-plugin-playwright';
import { rules } from 'eslint-plugin-regexp';
import { defineConfig } from 'oxlint';
import taraz from 'oxlint-plugin-taraz/plugin.config';

// --- [OPERATIONS] ----------------------------------------------------------------------

const replacedBy = (answer: string, entry: string): string => `\`${answer.replaceAll(' with ', '` with `')}\` from \`${entry}\` does this job`;

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    plugins: ['typescript', 'unicorn', 'oxc', 'import', 'promise', 'node', 'effecttsgo'],
    jsPlugins: ['@e18e/eslint-plugin', 'eslint-plugin-regexp'],
    settings: { playwright: { globalAliases: { test: ['it'] } } },
    extends: [taraz],
    categories: { correctness: 'error', suspicious: 'error', pedantic: 'error', perf: 'error', style: 'error', restriction: 'error', nursery: 'error' },
    options: { typeAware: true, denyWarnings: true, reportUnusedDisableDirectives: 'error', respectEslintDisableDirectives: false },
    rules: {
        // --- [E18E]

        ...Object.fromEntries(Object.keys(e18e.rules ?? {}).map((name) => [`e18e/${name}`, 'error'])),

        // --- [ESLINT]

        'class-methods-use-this': ['error', { ignoreOverrideMethods: true }],
        curly: ['error', 'multi-line'],
        'func-names': ['error', 'as-needed', { generators: 'never' }],
        'new-cap': ['error', { capIsNew: false }],
        'no-empty-pattern': ['error', { allowObjectPatternsAsParameters: true }],
        'no-param-reassign': ['error', { props: true }],
        'no-restricted-globals': [
            'error',
            {
                checkGlobalObject: true,
                globals: [
                    { name: 'Buffer', message: 'Import `Buffer` from `node:buffer`, so the load graph sees the host module' },
                    { name: 'chrome', message: 'Call extension APIs through `browser`, which Chrome 148 and later define beside `chrome`' },
                    ...['clearImmediate', 'queueMicrotask', 'setImmediate'].map((name) => ({ name, message: 'Schedule cooperative yields through `Effect.yieldNow`' })),
                    { name: 'clearInterval', message: 'Schedule repeating effects through `Effect.repeat` with a `Schedule`, with interruption in place of clearing handles' },
                    { name: 'clearTimeout', message: 'Schedule delays through `Effect.sleep` or `Effect.timeout`, with interruption in place of clearing handles' },
                ],
            },
        ],
        'no-restricted-imports': [
            'error',
            {
                paths: [
                    { name: 'jsonc-parser', importNames: ['parse', 'parseTree'], message: replacedBy('Jsonc', 'effect/encoding') },
                    { name: 'yaml', importNames: ['parse'], message: replacedBy('Yaml', 'effect/encoding') },
                    { name: 'embla-carousel', message: 'Build carousels with `Carousel` of `@rasm/web-ui`, over native scroll snap' },
                    { name: '@tanstack/charts/polar', importNames: ['pie'], message: 'Size slices with `pieSlices` of `@rasm/web-charts`, which keeps a chart with an amount below zero' },
                    { name: '@tanstack/charts/hierarchy/sunburst', importNames: ['sunburst'], message: 'Draw rings with `nestedSunburst` of `@rasm/web-charts`, which keeps a chart with an amount below zero and lists every row' },
                    { name: '@uppy/dashboard', message: 'Upload files through `FileDrop` from `effect/ui/kit` and `uploadObject` of `@rasm/object-storage`' },
                    { name: 'effect/ui/html/HtmlServerVite', message: 'Render with `HtmlServer.renderToHtml` and `HtmlServer.document` through `@rasm/web-hosting`, as `HtmlServerVite` deletes `index.html` and collides with Cloudflare/Node builders' },
                    { name: 'node:crypto', importNames: ['getRandomValues', 'randomBytes', 'randomInt', 'randomUUID'], message: replacedBy('SecureRandom', 'effect/crypto') },
                    { name: 'node:perf_hooks', importNames: ['performance'], message: 'Read monotonic time through `Clock` from `effect`' },
                    { name: 'node:process', importNames: ['hrtime', 'nextTick'], message: 'Read monotonic time through `Clock`, and yield through `Effect.yieldNow`' },
                    { name: 'node:process', importNames: ['env'], message: 'Read `process.env` at each use, as the `env` export keeps the object `process.env` held at import and misses a replaced environment' },
                    ...['node:timers', 'node:timers/promises'].map((name) => ({ name, message: 'Schedule delays and intervals through `Effect.sleep`, `Effect.repeat` with a `Schedule`, or `Effect.yieldNow`' })),
                ],
                patterns: [
                    ...Object.entries<Record<string, readonly (string | { readonly name: string; readonly allowImportNames: string[] })[]>>({
                        effect: {
                            BigDecimal: ['big.js', 'bignumber.js', 'decimal.js'],
                            ByteSize: ['bytes', 'pretty-bytes'],
                            'Cron with Schedule': ['cron-parser', 'croner'],
                            DateTime: ['date-fns', 'dayjs', 'luxon', 'moment'],
                            Duration: ['ms'],
                            'FileSystem.glob': ['fast-glob', 'globby'],
                            Glob: ['micromatch', 'minimatch', 'picomatch'],
                            'IgnoreFile with PathFilter': ['ignore'],
                            JsonPatch: ['rfc6902'],
                            JsonPointer: ['json-pointer', 'jsonpointer'],
                            Rational: ['fraction.js'],
                            SemVer: ['semver', 'verkit'],
                            TextDiff: [{ name: 'diff', allowImportNames: ['parsePatch', 'StructuredPatch', 'StructuredPatchHunk'] }],
                        },
                        'effect/crypto': { Digest: ['@noble/hashes/legacy.js', '@noble/hashes/sha2.js'], Kdf: ['@noble/hashes/argon2.js', '@noble/hashes/hkdf.js', '@noble/hashes/pbkdf2.js'], Mac: ['@noble/hashes/hmac.js'], SecureRandom: ['nanoid', 'ulid', 'uuid'] },
                        'effect/encoding': { Csv: ['csv-parse', 'csv-stringify', 'papaparse'], Ini: ['ini'], Json5: ['json5'], Sse: ['eventsource-parser'], Tar: ['tar', 'tar-stream'], Toml: ['smol-toml'], Xml: ['fast-xml-builder', 'fast-xml-parser'], Zip: ['adm-zip', 'archiver', 'fflate', 'jszip'] },
                        'effect/jose': { Jwt: ['jose'] },
                        'effect/net': { IpNetwork: ['netmask'] },
                        'effect/persistence': { UserDirectories: ['env-paths'] },
                        'effect/process': { CommandLine: ['shell-quote'] },
                        '@effect': { 'chat-discord': ['discord.js'], 'chat-slack': ['@slack/bolt', '@slack/web-api'], 'chat-teams': ['botbuilder'], 'chat-telegram': ['grammy', 'telegraf'], 'chat-whatsapp': ['whatsapp-web.js'] },
                    }).flatMap(([entry, modules]) => Object.entries(modules).flatMap(([module, rows]) => rows.map((row) => (typeof row === 'string' ? { name: row } : row)).map(({ name, ...allowed }) => ({ regex: `^${RegExp.escape(name)}(?:/|$)`, ...allowed, message: replacedBy(module, entry) })))),
                    {
                        regex: '(?:^|[/-])react(?:-[a-z-]+)?(?:/|$)',
                        message: 'Build web interfaces on `effect/ui`, with components of `@rasm/web-ui`, motion, drag and zoom of `@rasm/web-motion`, and input of `@rasm/web-interaction`. Icons of `lucide` go through `Icon`, and views that load or fail through `Component.lazy`',
                    },
                    { group: ['./**', '../**', '.', '..'], message: "Import the package's own modules through `#/` and other packages by name" },
                    { regex: '^@effect/platform-(?:browser|bun|cloudflare|deno|node)$', message: 'Import a service subpath such as `@effect/platform-node/NodeRuntime` to avoid evaluating every platform service' },
                    { regex: '^effect/chat/internal(?:/|$)', message: 'Use `Chat.withoutRetries` from `effect/chat` instead of importing internal retry state' },
                ],
            },
        ],
        'no-restricted-properties': [
            'error',
            { object: 'AbortSignal', property: 'timeout', message: 'Limit an effect through `Effect.timeout`, which reads `Clock`' },
            { object: 'Boolean', property: 'match', message: 'Choose between two values with a ternary' },
            { object: 'process', property: 'nextTick', message: 'Schedule cooperative yields through `Effect.yieldNow`' },
        ],
        'no-underscore-dangle': ['error', { allow: ['__error', '__unparsed__', '_meta', '_path', '_tag'] }],
        'no-unused-vars': ['error', { args: 'all', argsIgnorePattern: '^_', varsIgnorePattern: '^_', fix: { imports: 'safe-fix' } }],
        'no-use-before-define': ['error', { functions: false, classes: false, variables: false }],
        'no-warning-comments': ['error', { terms: ['eslint-disable', 'oxlint-disable'] }],
        'one-var': ['error', 'never'],

        // --- [IMPORT]

        'import/extensions': [
            'error',
            'never',
            {
                checkTypeImports: true,
                json: 'always',
                css: 'always',
                svg: 'always',
                pathGroupOverrides: [
                    { pattern: '#/**', action: 'enforce' },
                    { pattern: '**', action: 'ignore' },
                ],
            },
        ],
        'import/no-duplicates': ['error', { considerQueryString: true }],
        'import/no-unassigned-import': ['error', { allow: ['**/*.css', 'core-js/**', 'sh-syntax/vendors/wasm_exec', 'effect/schema/SchemaJITCompiler/enable'] }],

        // --- [NODE]

        'node/callback-return': ['error', ['callback', 'cb']],

        // --- [REGEXP]

        ...Object.fromEntries(Object.values(rules).map((rule) => [rule.meta.docs.ruleId, 'error'])),
        'regexp/letter-case': ['error', { unicodeEscape: 'ignore', hexadecimalEscape: 'ignore' }],
        'regexp/no-missing-g-flag': ['error', { strictTypes: false }],
        'regexp/optimal-quantifier-concatenation': ['error', { capturingGroups: 'ignore' }],

        // --- [TARAZ]

        'taraz/no-impure-ui-callback': ['error', { tables: { '@rasm/web-interaction/keyboard/shortcuts': ['Shortcuts'] } }],

        // --- [TYPESCRIPT]

        'typescript/ban-ts-comment': ['error', { 'ts-expect-error': true }],
        'typescript/consistent-type-assertions': ['error', { assertionStyle: 'never' }],
        'typescript/consistent-type-exports': ['error', { fixMixedExportsWithInlineTypeSpecifier: true }],
        'typescript/consistent-type-imports': ['error', { fixStyle: 'inline-type-imports' }],
        'typescript/explicit-member-accessibility': ['error', { accessibility: 'no-public' }],
        'typescript/no-base-to-string': ['error', { checkUnknown: true }],
        'typescript/no-confusing-void-expression': ['error', { ignoreArrowShorthand: true }],
        'typescript/no-inferrable-types': ['error', { ignoreParameters: true }],
        'typescript/no-namespace': ['error', { allowDeclarations: true }],

        // --- [UNICORN]

        'unicorn/import-style': ['error', { styles: { 'node:path': { named: true, default: false } }, checkDynamicImport: false }],
        'unicorn/no-instanceof-builtins': ['error', { useErrorIsError: true }],
        'unicorn/no-useless-undefined': ['error', { checkArguments: false, checkArrowFunctionBody: false }],
        'unicorn/text-encoding-identifier-case': ['error', { withDash: true }],

        // --- [HOLDS_CODE_TO_A_NUMBER]

        complexity: 'off',
        'id-length': 'off',
        'import/max-dependencies': 'off',
        'max-classes-per-file': 'off',
        'max-depth': 'off',
        'max-lines': 'off',
        'max-lines-per-function': 'off',
        'max-nested-callbacks': 'off',
        'max-params': 'off',
        'max-statements': 'off',
        'no-magic-numbers': 'off',
        'unicorn/max-nested-calls': 'off',

        // --- [ANOTHER_ROW_OWNS_IT]

        'e18e/no-spread-in-reduce': 'off',
        'e18e/prefer-array-at': 'off',
        'e18e/prefer-array-some': 'off',
        'e18e/prefer-charcode-at-in-loop': 'off',
        'e18e/prefer-date-now': 'off',
        'e18e/prefer-exponentiation-operator': 'off',
        'e18e/prefer-flatmap-over-map-flat': 'off',
        'e18e/prefer-includes': 'off',
        'e18e/prefer-nullish-coalescing': 'off',
        'e18e/prefer-object-has-own': 'off',
        'e18e/prefer-regex-test': 'off',
        'effecttsgo/async-function': 'off',
        'effecttsgo/node-builtin-import': 'off',
        'effecttsgo/schema-sync': 'off',
        'import/consistent-type-specifier-style': 'off',
        'import/default': 'off',
        'import/no-cycle': 'off',
        'import/no-nodejs-modules': 'off',
        'no-await-in-loop': 'off',
        'no-duplicate-imports': 'off',
        'no-empty-character-class': 'off',
        'no-eval': 'off',
        'no-implied-eval': 'off',
        'no-misleading-character-class': 'off',
        'no-negated-condition': 'off',
        'no-new-func': 'off',
        'no-undef': 'off',
        'no-useless-backreference': 'off',
        'node/no-process-env': 'off',
        'oxc/bad-replace-all-arg': 'off',
        'oxc/no-async-await': 'off',
        'prefer-promise-reject-errors': 'off',
        'regexp/no-control-character': 'off',
        'regexp/no-invalid-regexp': 'off',
        'regexp/no-useless-escape': 'off',
        'regexp/prefer-named-capture-group': 'off',
        'regexp/prefer-regexp-exec': 'off',
        'regexp/prefer-regexp-test': 'off',
        'regexp/require-unicode-regexp': 'off',
        'require-await': 'off',
        'require-unicode-regexp': 'off',
        'sort-imports': 'off',
        'taraz/no-chained-assertion': 'off',
        'typescript/ban-types': 'off',
        'typescript/no-implied-eval': 'off',
        'typescript/strict-boolean-expressions': 'off',
        'unicorn/no-anonymous-default-export': 'off',
        'unicorn/no-array-reverse': 'off',
        'unicorn/no-array-sort': 'off',
        'unicorn/no-nested-ternary': 'off',
        'unicorn/number-literal-case': 'off',
        'unicorn/prefer-includes': 'off',
        'unicorn/prefer-string-starts-ends-with': 'off',

        // --- [REFUSES_EXPRESSION_FORMS]

        'effecttsgo/yield-in-call-argument': 'off',
        'no-ternary': 'off',
        'no-undefined': 'off',
        'oxc/no-map-spread': 'off',
        'oxc/no-optional-chaining': 'off',
        'oxc/no-rest-spread-properties': 'off',
        'unicorn/no-array-callback-reference': 'off',
        'unicorn/no-array-for-each': 'off',
        'unicorn/no-array-reduce': 'off',
        'unicorn/no-null': 'off',

        // --- [MOVES_CODE_FROM_ITS_CALLER]

        'e18e/prefer-static-regex': 'off',
        'unicorn/consistent-function-scoping': 'off',

        // --- [DEMANDS_TEXT_NO_READER_USES]

        'effecttsgo/missing-concurrency-option': 'off',
        'typescript/explicit-function-return-type': 'off',
        'typescript/explicit-module-boundary-types': 'off',
        'typescript/no-unnecessary-type-arguments': 'off',
        'typescript/prefer-readonly-parameter-types': 'off',
        'unicorn/require-array-join-separator': 'off',
        'unicorn/require-number-to-fixed-digits-argument': 'off',

        // --- [ASKS_FOR_A_REFUSED_FORM]

        'effecttsgo/no-static-layer-on-service': 'off',
        'import/no-named-export': 'off',
        'import/prefer-default-export': 'off',
        'promise/prefer-await-to-callbacks': 'off',
        'promise/prefer-await-to-then': 'off',
        'regexp/hexadecimal-escape': 'off',
        'typescript/promise-function-async': 'off',
        'unicorn/no-document-cookie': 'off',
        'unicorn/prefer-export-from': 'off',

        // --- [REPLACES_NATIVE_MEMBERS]

        'e18e/prefer-array-from-map': 'off',
        'e18e/prefer-inline-equality': 'off',
        'e18e/prefer-slice-over-split-index': 'off',
        'effecttsgo/new-schema-class': 'off',
        'effecttsgo/prefer-effect-array': 'off',
        'effecttsgo/prefer-effect-record': 'off',
        'effecttsgo/prefer-effect-string': 'off',
        'regexp/prefer-quantifier': 'off',

        // --- [REPORTS_CORRECT_CODE]

        'e18e/no-indexof-equality': 'off',
        'e18e/prefer-spread-syntax': 'off',
        'effecttsgo/api-stability-leak': 'off',
        'effecttsgo/experimental-api-usage': 'off',
        'effecttsgo/missing-pipeable-signature': 'off',
        'effecttsgo/process-env': 'off',
        'effecttsgo/strict-effect-provide': 'off',
        'effecttsgo/unstable-api-usage': 'off',
        'import/no-commonjs': 'off',
        'no-bitwise': 'off',
        'no-redeclare': 'off',
        'no-template-curly-in-string': 'off',
        'no-unused-private-class-members': 'off',
        'node/no-sync': 'off',
        'node/no-top-level-await': 'off',
        'promise/valid-params': 'off',
        'regexp/no-obscure-range': 'off',
        'sort-keys': 'off',
        'typescript/consistent-type-definitions': 'off',
        'typescript/method-signature-style': 'off',
        'typescript/no-generated-empty-object-type': 'off',
        'typescript/no-invalid-void-type': 'off',
        'typescript/no-misused-spread': 'off',
        'typescript/no-unnecessary-type-parameters': 'off',
        'typescript/no-unsafe-class-instance-assignment': 'off',
        'typescript/no-unsafe-enum-assignment': 'off',
        'typescript/unbound-method': 'off',
        'unicorn/explicit-length-check': 'off',
        'unicorn/no-array-method-this-argument': 'off',
        'unicorn/prefer-code-point': 'off',
        'unicorn/prefer-number-coercion': 'off',
        'unicorn/prefer-query-selector': 'off',
        'unicorn/prefer-spread': 'off',
        'unicorn/relative-url-style': 'off',
        'unicorn/require-post-message-target-origin': 'off',
        'unicorn/throw-new-error': 'off',
    },

    ignorePatterns: ['**/*.min.js'],
    overrides: [
        { files: ['**/{*.config,browser-provider,codegen,icons,main,main.worker,plugin,rule,sdks,version-actions,worker-types}.ts'], rules: { 'import/no-anonymous-default-export': 'off', 'import/no-default-export': 'off' } },
        { files: ['**/*.gpu.ts'], rules: { 'logical-assignment-operators': 'off', 'no-useless-assignment': 'off', 'operator-assignment': 'off', 'prefer-destructuring': 'off', 'unicorn/prefer-ternary': 'off' } },
        { files: ['**/premierepro/**/*.ts'], jsPlugins: ['@adobe/eslint-plugin-premierepro'], rules: Object.fromEntries(Object.entries(premierepro.rules).flatMap(([name, rule]) => (rule.meta.docs?.requiresTypeChecking === true ? [] : [[`@adobe/premierepro/${name}`, 'error']]))) },
        {
            files: ['**/*.es5.ts'],
            rules: {
                'e18e/prefer-array-to-reversed': 'off',
                'e18e/prefer-array-to-sorted': 'off',
                'e18e/prefer-array-to-spliced': 'off',
                'e18e/prefer-get-or-insert': 'off',
                'e18e/prefer-static-collator': 'off',
                'e18e/prefer-url-canparse': 'off',
                'effecttsgo/global-json': 'off',
                'effecttsgo/prefer-effect-number': 'off',
                'no-nested-ternary': 'off',
                'no-param-reassign': 'error',
                'no-throw-literal': 'off',
                'prefer-named-capture-group': 'off',
                'prefer-object-has-own': 'off',
                'regexp/prefer-lookaround': 'off',
                'regexp/require-unicode-sets-regexp': 'off',
                'taraz/no-chained-assertion': 'error',
                'typescript/consistent-type-assertions': 'off',
                'typescript/no-base-to-string': 'off',
                'typescript/no-unsafe-type-assertion': 'off',
                'typescript/only-throw-error': 'off',
                'typescript/prefer-string-starts-ends-with': 'off',
                'unicorn/prefer-at': 'off',
                'unicorn/prefer-number-properties': 'off',
                'unicorn/prefer-string-replace-all': 'off',
            },
        },
        { files: ['**/*.worker.ts'], rules: { 'taraz/no-reexport': 'off', 'unicorn/prefer-blob-reading-methods': 'off' } },
        { files: ['**/*.d.ts'], rules: { 'import/unambiguous': 'off' } },
        { files: ['**/{nested-sunburst,pie-slices}.ts'], rules: { 'no-restricted-imports': 'off' } },
        { files: ['**/claude-mods/{hooks,host}/**/*.ts'], rules: { 'func-style': 'off' } },
        { files: ['tests/**/*.ts'], rules: { 'taraz/no-async-function': 'off' } },
        { files: ['tests/**/*.ts'], excludeFiles: ['tests/support/**'], rules: { 'taraz/no-second-export': 'off' } },
        { files: ['**/*.{config.ts,js}', '**/developer/**', 'tests/**'], rules: { 'effecttsgo/process-env-in-effect': 'off' } },
        {
            files: ['**/*.{spec,media}.ts', 'tests/support/typescript/testing/playwright/**/*.ts'],
            jsPlugins: ['eslint-plugin-playwright'],
            rules: {
                ...Object.fromEntries(Object.keys(playwright.rules).map((name) => [`playwright/${name}`, 'error'])),
                'playwright/consistent-spacing-between-blocks': 'off',
                'playwright/expect-expect': 'off',
                'playwright/max-expects': 'off',
                'playwright/max-nested-describe': 'off',
                'playwright/no-conditional-expect': 'off',
                'playwright/no-conditional-in-test': 'off',
                'playwright/no-magic-timeouts': 'off',
                'playwright/no-nth-methods': 'off',
                'playwright/no-raw-locators': 'off',
                'playwright/no-standalone-expect': 'off',
                'playwright/no-template-literal-title': 'off',
                'playwright/prefer-ending-with-an-expect': 'off',
                'playwright/require-hook': 'off',
                'playwright/require-soft-assertions': 'off',
                'playwright/require-tags': 'off',
                'playwright/require-top-level-describe': 'off',
            },
        },
        {
            files: ['**/*.test.ts'],
            plugins: ['vitest'],
            rules: {
                'vitest/consistent-test-it': ['error', { fn: 'it' }],
                'vitest/expect-expect': ['error', { assertFunctionNames: ['expect', 'assert*', 'Assert.*', '*.expect'] }],
                'vitest/max-expects': 'off',
                'vitest/max-nested-describe': 'off',
                'vitest/no-importing-vitest-globals': 'off',
                'vitest/no-large-snapshots': 'off',
                'vitest/no-standalone-expect': ['error', { additionalTestBlockFunctions: ['it', 'it.concurrent', 'it.concurrent.for', 'it.each', 'it.for', 'it.effect', 'it.effect.each', 'it.live', 'it.live.each', 'it.prop', 'test', 'test.concurrent', 'test.concurrent.for', 'test.each', 'test.for'] }],
                'vitest/prefer-called-times': 'off',
                'vitest/prefer-describe-function-title': 'off',
                'vitest/prefer-expect-assertions': ['error', { onlyFunctionsWithExpectInLoop: true, onlyFunctionsWithExpectInCallback: true }],
                'vitest/prefer-lowercase-title': ['error', { ignore: ['describe'] }],
                'vitest/prefer-to-be-falsy': 'off',
                'vitest/prefer-to-be-truthy': 'off',
                'vitest/require-hook': 'off',
                'vitest/require-test-timeout': 'off',
                'vitest/require-top-level-describe': 'off',
                'vitest/valid-title': ['error', { ignoreTypeOfDescribeName: true }],
            },
        },
        {
            files: ['**/*.js'],
            rules: {
                'taraz/no-async-function': 'off',
                'effecttsgo/global-json': 'off',
                'effecttsgo/prefer-effect-number': 'off',
                'effecttsgo/strict-boolean-expressions': 'off',
                'import/unambiguous': 'off',
                'typescript/no-unsafe-argument': 'off',
                'typescript/no-unsafe-assignment': 'off',
                'typescript/no-unsafe-call': 'off',
                'typescript/no-unsafe-member-access': 'off',
                'typescript/no-unsafe-return': 'off',
                'typescript/prefer-nullish-coalescing': 'off',
            },
        },
        { files: ['**/plugins/claude/*/workflows/*.js'], rules: { 'import/exports-last': 'off', 'unicorn/prefer-module': 'off' } },
    ],
});
