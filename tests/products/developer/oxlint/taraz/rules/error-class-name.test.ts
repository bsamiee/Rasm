import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('error-class-name', {
    valid: [
        { name: 'allows Schema.TaggedError classes ending in Error', code: `import { Schema } from 'effect'; class ReadError extends Schema.TaggedError<ReadError>()('ReadError', {}) {}` },
        { name: 'allows non-Effect TaggedError classes and dynamically chosen superclasses', code: `import { Schema as OtherSchema } from 'other'; import { Schema } from 'effect'; class Missing extends OtherSchema.TaggedError<Missing>()('Missing', {}) {} class Dynamic extends choose(Schema.TaggedError) {}` },
    ],
    invalid: [
        {
            name: 'suggests appending Error to a private Schema.TaggedError class and its self type argument',
            code: `import { Schema } from 'effect';\nclass Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}`,
            errors: [{ messageId: 'suffix', line: 2, suggestions: [{ messageId: 'suffix', output: `import { Schema } from 'effect';\nclass MissingError extends Schema.TaggedError<MissingError>()('Missing', {}) {}` }] }],
        },
        {
            name: 'suggests appending Error when extending a local base constant built from Schema.TaggedError',
            code: `import * as Runtime from 'effect';\nconst Base = Runtime.Schema.TaggedError<Missing>()('Missing', {});\nclass Missing extends Base {}`,
            errors: [{ messageId: 'suffix', line: 3, suggestions: [{ messageId: 'suffix', output: `import * as Runtime from 'effect';\nconst Base = Runtime.Schema.TaggedError<MissingError>()('Missing', {});\nclass MissingError extends Base {}` }] }],
        },
        { name: 'reports an exported error class without emitting a rename suggestion', code: `import { Schema } from 'effect';\nexport class Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}`, errors: [{ messageId: 'suffix', line: 2, suggestions: null }] },
    ],
});
