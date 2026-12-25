import type { ESTree } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const CONSTRUCTORS = { Effect: ['all', 'fail', 'gen', 'promise', 'succeed', 'suspend', 'sync', 'try', 'tryPromise'] };
const RETURNS_EFFECT = { Layer: ['build', 'buildWithMemoMap', 'buildWithScope', 'forkMemoMap', 'launch'], Stream: /^(?:run[A-Z]\w*|mk(?:ArrayBuffer|String|Uint8Array)|run|to(?:AsyncIterableEffect|PubSub|PubSubTake|Pull|Queue|ReadableStreamEffect))$/v };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isBuilt = (program: Program, input: Site, reader: ESTree.Node): boolean => {
    const { type, name, node } = program.definition(input) ?? {};
    const declaration = Nodes.constant(node);
    const origin = declaration?.init;
    const isConstructed = origin?.type === 'CallExpression' ? program.is(origin.callee, CONSTRUCTORS) : program.is(origin, { Effect: ['void'] });
    const block = declaration?.parent.parent;
    const enclosing = Nodes.closest(reader, (ancestor): ancestor is typeof ancestor => ancestor.parent === block || !Nodes.isOwn(ancestor));
    const isBefore = declaration?.id.type === 'Identifier' && Nodes.annotation(declaration.id) === undefined && block !== undefined && enclosing?.parent === block && Nodes.isOwn(enclosing) && declaration.range[1] <= enclosing.range[0];
    const isParameter = type === 'Parameter' && Nodes.isCallable(node) && node.body !== null && Nodes.contains(node.body, reader) && program.isFixed(input) && program.is(Nodes.as(Nodes.annotation(name), 'TSTypeReference')?.typeName, { Effect: ['Effect'] });
    return (isConstructed && isBefore) || isParameter;
};

const readsGenerator = (program: Program, node: ESTree.Node): boolean => program.isSuspended(node) || program.has(node, (held) => held.type === 'MetaProperty' || (held.type === 'Identifier' && (held.name === 'arguments' || held.name === 'eval')));

// --- [COMPOSITION] ---------------------------------------------------------------------

const generators = defineRules(import.meta.url, {
    'no-projection-generator': {
        type: 'suggestion',
        description: 'Report an Effect generator that only projects the result of an already constructed Effect',
        messages: { project: { fix: 'Map the result with `Effect.map` directly' }, identity: { fix: 'Use the Effect directly to return its result' } },
        uses: { Effect: ['gen'] },
        member: (member, program) => {
            const node = Nodes.call(member);
            const generator = node?.arguments.length === 1 ? Nodes.as(node.arguments[0], 'FunctionExpression') : undefined;
            const isPlain = generator?.generator === true && !generator.async && generator.id === null && generator.params.length === 0 && (generator.returnType ?? null) === null;
            const [first, last, ...others] = isPlain ? (generator.body?.body ?? []) : [];
            const [binding, ...bindings] = first?.type === 'VariableDeclaration' && first.kind === 'const' ? first.declarations : [];
            const step = Nodes.as(binding?.init, 'YieldExpression');
            const result = others.length + bindings.length === 0 ? Nodes.as(last, 'ReturnStatement')?.argument : undefined;
            const isIdentity = result?.type === 'Identifier' && program.definition(result)?.node === binding;
            return (
                node !== undefined &&
                binding !== undefined &&
                result !== null &&
                result !== undefined &&
                step?.delegate === true &&
                step.argument?.type === 'Identifier' &&
                isBuilt(program, step.argument, node) &&
                !readsGenerator(program, binding.id) &&
                !readsGenerator(program, result) && { node, messageId: isIdentity ? 'identity' : 'project', captures: { $effect: step.argument, $binding: binding.id, $result: result }, to: isIdentity ? '$effect' : 'Effect.map($effect, ($binding) => $result)' }
            );
        },
    },
    'no-untraced-trailing-step': {
        type: 'problem',
        description: 'Report a trailing `Effect.fn` step returning no effect, which drops its span',
        messages: { untraced: '`{{step}}` returns a value outside `Effect`, so the span is dropped. Apply this step after the traced `Effect.fn` call.' },
        uses: { Effect: ['fn'] },
        member: (member, program) => {
            const named = Nodes.call(member);
            const step = Nodes.call(named)?.arguments.at(-1);
            const operation = Nodes.head(program.origin(step));
            const isNamed = typeof program.value(named?.arguments[0])?.value === 'string';
            return step !== undefined && isNamed && program.is(operation, { Layer: /./v, Stream: /./v }) && !program.is(operation, RETURNS_EFFECT) && { node: step, messageId: 'untraced', data: { step: program.text(step) } };
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { generators };
