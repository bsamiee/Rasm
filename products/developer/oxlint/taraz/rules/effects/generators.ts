import type { ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONSTRUCTORS = { Effect: ['all', 'fail', 'gen', 'promise', 'succeed', 'suspend', 'sync', 'try', 'tryPromise'] };
const BUILDS = { Layer: ['build', 'buildWithMemoMap', 'buildWithScope', 'forkMemoMap', 'launch'] };
const CONSUMES = { Stream: /^(?:run[A-Z]\w*|run|mk(?:String|ArrayBuffer|Uint8Array)|to(?:Pull|AsyncIterableEffect|ReadableStreamEffect|PubSub|PubSubTake|Queue))$/u };

// --- [COMPOSITION] ---------------------------------------------------------------------

const generators = Rule.family(import.meta.url, {
    'no-projection-generator': {
        type: 'suggestion',
        description: 'Report an Effect generator that only projects the result of an already constructed Effect',
        messages: { project: { fix: 'Map the result with `Effect.map` directly' }, identity: { fix: 'Use the Effect directly to return its result' } },
        uses: { Effect: ['gen'] },
        member: (member, { sourceCode }) => {
            const call = Nodes.call(member);
            const generator = call?.arguments.length === 1 ? call.arguments[0] : undefined;
            const body = generator?.type === 'FunctionExpression' && generator.generator && !generator.async && generator.id === null && generator.params.length === 0 && (generator.returnType ?? null) === null ? (generator.body?.body ?? []) : [];
            const [first, last] = body;
            const binding = first?.type === 'VariableDeclaration' && first.kind === 'const' && first.declarations.length === 1 ? first.declarations[0] : undefined;
            const step = binding?.init;
            const input = step?.type === 'YieldExpression' && step.delegate ? step.argument : null;
            const result = body.length === 2 && last?.type === 'ReturnStatement' ? last.argument : null;
            const variable = input?.type === 'Identifier' ? Scopes.resolve(sourceCode, input) : undefined;
            const definition = Scopes.definition(variable);
            const defined = definition?.node;
            const declared = Nodes.constant(defined);
            const declaration = declared?.id.type === 'Identifier' && (declared.id.typeAnnotation ?? null) === null ? declared.parent : undefined;
            const origin = defined?.type === 'VariableDeclarator' ? defined.init : undefined;
            const constructed = origin?.type === 'CallExpression' ? Members.is(sourceCode, origin.callee, CONSTRUCTORS) : Members.is(sourceCode, origin, { Effect: ['void'] });
            const sameBlock = call === undefined || declaration === undefined ? undefined : Nodes.closest(call, (ancestor): ancestor is typeof ancestor => ancestor.parent === declaration.parent || Nodes.isCallable(ancestor) || Nodes.isClass(ancestor));
            const initialized = constructed && declaration !== undefined && sameBlock?.parent === declaration.parent && !Nodes.isCallable(sameBlock) && !Nodes.isClass(sameBlock) && declaration.range[1] <= sameBlock.range[0];
            const annotation = definition?.type === 'Parameter' ? definition.name.typeAnnotation?.typeAnnotation : undefined;
            const parameter = annotation?.type === 'TSTypeReference' && Members.is(sourceCode, annotation.typeName, { Effect: ['Effect'] }) && Nodes.isCallable(defined) && defined.body !== null && call !== undefined && Nodes.contains(defined.body, call) && Scopes.isFixed(variable);
            const readsGenerator = (node: ESTree.Node) => Nodes.isSuspended(sourceCode, node) || Nodes.has(sourceCode, node, { matches: (held) => held.type === 'MetaProperty' || (held.type === 'Identifier' && ['arguments', 'eval'].includes(held.name)) });
            const isIdentity = result?.type === 'Identifier' && Scopes.definition(Scopes.resolve(sourceCode, result))?.node === binding;
            return call !== undefined && input !== null && (initialized || parameter) && result !== null && binding !== undefined && !readsGenerator(binding.id) && !readsGenerator(result)
                ? [{ node: call, messageId: isIdentity ? 'identity' : 'project', captures: { $effect: input, $binding: binding.id, $result: result }, to: isIdentity ? '$effect' : 'Effect.map($effect, ($binding) => $result)' }]
                : [];
        },
    },
    'no-untraced-trailing-step': {
        type: 'problem',
        description: 'Report a trailing `Effect.fn` step returning no effect, which drops its span',
        messages: {
            untraced: '`{{step}}` returns a value outside `Effect`, so the span is dropped. Apply this step after the traced `Effect.fn` call.',
        },
        uses: { Effect: ['fn'] },
        member: (member, { sourceCode }) => {
            const named = Nodes.call(member);
            const step = Nodes.call(named)?.arguments.at(-1);
            const operation = Nodes.head(Scopes.origin(sourceCode, step));
            const namedSpan = typeof Scopes.value(sourceCode, named?.arguments[0])?.value === 'string';
            const returnsEffect = Members.is(sourceCode, operation, BUILDS) || Members.is(sourceCode, operation, CONSUMES);
            return step !== undefined && namedSpan && Members.is(sourceCode, operation, { Layer: /./u, Stream: /./u }) && !returnsEffect ? [{ node: step, messageId: 'untraced', data: { step: sourceCode.getText(step) } }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { generators };
