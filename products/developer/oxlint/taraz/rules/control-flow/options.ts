import { Edits } from '#/ast/edits';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import type { Captures } from '#/ast/templates';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VARIANTS = new Map([
    ['Option', { absent: 'onNone', field: undefined, present: 'onSome', value: 'value' }],
    ['Result', { absent: 'onFailure', field: 'failure', present: 'onSuccess', value: 'success' }],
    ['Exit', { absent: 'onFailure', field: 'cause', present: 'onSuccess', value: 'value' }],
]);
const CONSTRUCTORS = new Map([
    ['fromUndefinedOr', 'undefined'],
    ['fromNullOr', 'null'],
    ['fromNullishOr', undefined],
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const options = Rule.family(import.meta.url, {
    'no-guarded-unwrap': {
        type: 'suggestion',
        description: 'Report a ternary testing a variant guard whose arm reads the narrowed payload by hand',
        messages: {
            unwrapped: { fix: '`{{guard}}` tests `{{subject}}` and an arm reads `{{subject}}.{{field}}`, fold both arms with `{{module}}.match`' },
            direct: { fix: 'Read the value or its fallback with `{{module}}.{{method}}({{subject}})`' },
        },
        uses: { Option: ['isNone', 'isSome'], Result: ['isFailure', 'isSuccess'], Exit: ['isFailure', 'isSuccess'] },
        member: (guard, { sourceCode }) => {
            const node = Nodes.call(guard);
            const subject = node?.arguments[0];
            const { module = '', name = '' } = Members.of(sourceCode, guard) ?? {};
            const variant = VARIANTS.get(module);
            const test = node?.parent.type === 'UnaryExpression' && node.parent.operator === '!' ? node.parent : node;
            const ternary = test?.parent.type === 'ConditionalExpression' && test.parent.test === test ? test.parent : undefined;
            const holds = (name === 'isSome' || name === 'isSuccess') === (test === node);
            const arms = ternary === undefined || Nodes.isSuspended(sourceCode, ternary) ? [] : [holds ? ternary.alternate : ternary.consequent, holds ? ternary.consequent : ternary.alternate];
            const variable = subject === undefined || arms.length === 0 ? undefined : Scopes.resolve(sourceCode, subject);
            const folded = arms.map((arm, position) => {
                const field = position === 0 ? variant?.field : variant?.value;
                const reads = variable?.references.filter(({ identifier }) => Nodes.contains(arm, identifier)).map(({ identifier }) => identifier) ?? [];
                const accesses = reads.flatMap(({ parent }) => (field !== undefined && parent.type === 'MemberExpression' && Nodes.key(parent) === field ? [parent] : []));
                const isFree = field === undefined || (!Scopes.binds(sourceCode.getScope(arm), field) && !Scopes.references(sourceCode, arm).some(({ identifier }) => identifier.name === field));
                return { arm, accesses, field, isFree, isWhole: accesses.length === reads.length };
            });
            const [absent, present] = folded;
            const first = folded.toSorted((left, right) => left.arm.range[0] - right.arm.range[0]).find(({ accesses }) => accesses.length > 0);
            const isUndefined = absent !== undefined && Scopes.isGlobal(sourceCode, absent.arm, 'undefined');
            const isDirect = module !== 'Exit' && present?.accesses.some((access) => access === present.arm) === true && (isUndefined || (absent?.arm.type === 'Literal' && absent.arm.value === null));
            const method = isUndefined ? 'getOrUndefined' : 'getOrNull';
            const [failure, success] = folded.map(({ accesses, field }, position) => `${(position === 0 ? variant?.absent : variant?.present) ?? ''}: (${accesses.length > 0 ? (field ?? '') : ''}) => $${position === 0 ? 'absent' : 'present'}`);
            const read = ({ arm, accesses, field = '' }: (typeof folded)[number]) =>
                Edits.apply(
                    sourceCode,
                    arm,
                    accesses.map(({ range }) => ({ range, text: field })),
                );
            const captures = subject === undefined || absent === undefined || present === undefined ? undefined : { $subject: subject, $absent: read(absent), $present: read(present) };
            const to = folded.every(({ accesses, isFree }) => isFree || accesses.length === 0) ? `${module}.match($subject, { ${failure ?? ''}, ${success ?? ''} })` : undefined;
            return ternary !== undefined && captures !== undefined && first !== undefined && folded.every(({ isWhole }) => isWhole) && Scopes.isFixed(variable)
                ? [{ node: ternary, messageId: isDirect ? 'direct' : 'unwrapped', captures, data: { guard: sourceCode.getText(guard), field: first.field, module, method }, to: isDirect ? `${module}.${method}($subject)` : to }]
                : [];
        },
    },
    'no-restated-match': {
        type: 'suggestion',
        description: 'Report a match with an arm that returns its own case unchanged',
        messages: { restated: { fix: 'One arm returns its case unchanged. `Option.flatMap`, `Option.exists`, or `getOrElse` states the other arm alone' } },
        templates: [
            ...['Option.none', '() => Option.none()'].map((none) => ({ from: `Option.match($value, { onNone: ${none}, onSome: $project })`, to: 'Option.flatMap($value, $project)' })),
            ...['Function.constFalse', '() => false'].map((none) => ({ from: `Option.match($value, { onNone: ${none}, onSome: $project })`, to: 'Option.exists($value, $project)', when: ({ $project }: Captures) => $project !== undefined && Nodes.isBoolean(Nodes.returned($project) ?? $project) })),
            ...['Function.identity', '($same) => $same'].flatMap((same) => [
                { from: `Option.match($value, { onNone: $fallback, onSome: ${same} })`, to: 'Option.getOrElse($value, $fallback)' },
                { from: `Result.match($value, { onFailure: $fallback, onSuccess: ${same} })`, to: 'Result.getOrElse($value, $fallback)' },
            ]),
        ].map((row) => ({ messageId: 'restated' as const, ...row })),
    },
    'prefer-undefined-or': {
        type: 'suggestion',
        description: 'Report a temporary `Option` around a value already using `undefined` or `null` for absence',
        messages: {
            coalesce: { fix: '`Option.fromNullishOr` already treats null and undefined as absent. Drop the redundant fallback' },
            wrapped: { fix: 'The `Option` lives for one match. Call `UndefinedOr.match({{value}}, { onUndefined, onDefined })`' },
            mapped: { fix: 'The `Option` lives for one projection. Call `UndefinedOr.map({{value}}, project)`' },
            direct: { fix: 'The `Option` round trip returns `{{value}}` unchanged' },
            nullish: { fix: 'The `Option` round trip only normalizes absence. Choose the absent case of `{{value}}` with `??`' },
            fallback: { fix: 'The `Option` lives for one fallback. Choose the supplied fallback where `{{value}}` is absent, keeping it lazy' },
            presence: { fix: 'The `Option` lives for one presence test. Compare `{{value}}` directly' },
        },
        templates: [
            { messageId: 'coalesce', from: 'Option.fromNullishOr($value ?? null)', to: 'Option.fromNullishOr($value)' },
            { messageId: 'coalesce', from: 'Option.fromNullishOr($value ?? undefined)', to: 'Option.fromNullishOr($value)' },
            { messageId: 'wrapped', from: 'Option.match(Option.fromUndefinedOr($value), { onNone: $absent, onSome: $present })', to: 'UndefinedOr.match($value, { onUndefined: $absent, onDefined: $present })' },
            { messageId: 'wrapped', from: 'Option.match(Option.fromUndefinedOr($value), $cases)' },
            { messageId: 'mapped', from: 'Option.getOrUndefined(Option.map(Option.fromUndefinedOr($value), $project))', to: 'UndefinedOr.map($value, $project)' },
            ...CONSTRUCTORS.entries().flatMap(([from, absent]) => {
                const option = `Option.${from}($value)`;
                const isAbsent = absent === undefined ? 'Predicate.isNullish($value)' : `$value === ${absent}`;
                const isPresent = absent === undefined ? 'Predicate.isNotNullish($value)' : `$value !== ${absent}`;
                const choose = (fallback: string) => (absent === undefined ? `$value ?? ${fallback}` : `$value === ${absent} ? ${fallback} : $value`);
                const isRepeatable = ({ $value }: Captures) => absent === undefined || $value?.type === 'Identifier';
                return [
                    { messageId: absent === 'undefined' ? 'direct' : 'nullish', from: `Option.getOrUndefined(${option})`, to: absent === 'undefined' ? '$value' : '$value ?? undefined' },
                    { messageId: absent === 'null' ? 'direct' : 'nullish', from: `Option.getOrNull(${option})`, to: absent === 'null' ? '$value' : '$value ?? null' },
                    { messageId: 'presence', from: `Option.isSome(${option})`, to: isPresent },
                    { messageId: 'presence', from: `Option.isNone(${option})`, to: isAbsent },
                    { messageId: 'fallback', from: `Option.getOrElse(${option}, () => $fallback)`, to: choose('$fallback'), when: isRepeatable },
                    { messageId: 'fallback', from: `Option.getOrElse(${option}, $read)`, to: choose('$read()'), when: (captures: Captures) => isRepeatable(captures) && captures['$read']?.type === 'Identifier' },
                    { messageId: 'fallback', from: `Option.getOrElse(${option}, $read)` },
                ] as const;
            }),
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { options };
