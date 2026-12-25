import { Edits } from '#/ast/edits';
import { Nodes } from '#/ast/nodes';
import type { Captures } from '#/ast/templates';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const VARIANTS = new Map([
    ['Option', { absent: { handler: 'onNone', field: undefined }, present: { handler: 'onSome', field: 'value' } }],
    ['Result', { absent: { handler: 'onFailure', field: 'failure' }, present: { handler: 'onSuccess', field: 'success' } }],
    ['Exit', { absent: { handler: 'onFailure', field: 'cause' }, present: { handler: 'onSuccess', field: 'value' } }],
]);
const CONSTRUCTORS = new Map([
    ['fromUndefinedOr', 'undefined'],
    ['fromNullOr', 'null'],
    ['fromNullishOr', undefined],
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const variants = defineRules(import.meta.url, {
    'no-guarded-unwrap': {
        type: 'suggestion',
        description: 'Report a ternary testing a variant guard whose arm reads the narrowed payload by hand',
        messages: { unwrapped: { fix: '`{{guard}}` tests `{{subject}}` and an arm reads `{{subject}}.{{field}}`, fold both arms with `{{module}}.match`' }, direct: { fix: 'Read the value or its fallback with `{{module}}.{{method}}({{subject}})`' } },
        uses: { Option: ['isNone', 'isSome'], Result: ['isFailure', 'isSuccess'], Exit: ['isFailure', 'isSuccess'] },
        member: (guard, program) => {
            const call = Nodes.call(guard);
            const [subject] = call?.arguments ?? [];
            const { module = '', name = '' } = program.member(guard) ?? {};
            const variant = VARIANTS.get(module);
            const negation = Nodes.owner(call, 'UnaryExpression', 'argument');
            const ternary = Nodes.owner(negation?.operator === '!' ? negation : call, 'ConditionalExpression', 'test');
            const variable = program.variable(subject);
            const isPresent = (name === 'isSome' || name === 'isSuccess') === (negation === undefined);
            const folded = (ternary === undefined ? [] : [ternary.consequent, ternary.alternate]).map((arm, position) => {
                const { field, handler } = variant?.[(position === 0) === isPresent ? 'present' : 'absent'] ?? { field: undefined, handler: '' };
                const reads = program.reads(variable).filter((read) => Nodes.contains(arm, read));
                const accesses = reads.flatMap((read) => {
                    const access = Nodes.owner(read, 'MemberExpression', 'object');
                    return access !== undefined && field !== undefined && Nodes.key(access) === field ? [{ access, range: access.range, text: field }] : [];
                });
                const isFree = accesses.length === 0 || field === undefined || (!program.binds(arm, field) && !program.references(arm).some(({ identifier }) => identifier.name === field));
                return { arm, accesses, field, isFree, isWhole: accesses.length === reads.length, handler: `${handler}: (${accesses[0]?.text ?? ''}) => $${handler}`, piece: [`$${handler}`, Edits.apply(program, arm, accesses)] as const };
            });
            const [present, absent] = isPresent ? folded : folded.toReversed();
            const read = folded.find(({ accesses }) => accesses.length > 0);
            const isUndefined = program.isGlobal(absent?.arm, 'undefined');
            const isDirect = module !== 'Exit' && present?.accesses.some(({ access }) => access === present.arm) === true && (isUndefined || (absent?.arm.type === 'Literal' && absent.arm.value === null));
            const method = isUndefined ? 'getOrUndefined' : 'getOrNull';
            const match = folded.every(({ isFree }) => isFree) ? `${module}.match($subject, { ${absent?.handler ?? ''}, ${present?.handler ?? ''} })` : undefined;
            return (
                ternary !== undefined &&
                subject !== undefined &&
                read !== undefined &&
                !program.isSuspended(ternary) &&
                program.isFixed(variable) &&
                folded.every(({ isWhole }) => isWhole) && {
                    node: ternary,
                    messageId: isDirect ? 'direct' : 'unwrapped',
                    captures: { $subject: subject, ...Object.fromEntries(folded.map(({ piece }) => piece)) },
                    data: { guard: program.text(guard), field: read.field, module, method },
                    to: isDirect ? `${module}.${method}($subject)` : match,
                }
            );
        },
    },
    'no-restated-match': {
        type: 'suggestion',
        description: 'Report a match with an arm that returns its own case unchanged',
        messages: { restated: { fix: 'One arm returns its case unchanged. `Option.flatMap` or `Result.getOrElse` states the other arm alone' } },
        templates: [
            ...['Option.none', '() => Option.none()'].map((none) => ({ messageId: 'restated' as const, from: `Option.match($value, { onNone: ${none}, onSome: $project })`, to: 'Option.flatMap($value, $project)' })),
            ...['Function.identity', '($same) => $same'].map((same) => ({ messageId: 'restated' as const, from: `Result.match($value, { onFailure: $fallback, onSuccess: ${same} })`, to: 'Result.getOrElse($value, $fallback)' })),
        ],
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

export { variants };
