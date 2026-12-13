import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const AT = new Set(['at']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const array = (sourceCode: SourceCode, source: ESTree.Node) => {
    const subject = Nodes.unwrap(source);
    const declaration = Scopes.definition(Scopes.resolve(sourceCode, subject));
    const annotation = declaration?.name.typeAnnotation?.typeAnnotation;
    const made = declaration?.node.type === 'VariableDeclarator' && declaration.node.parent.kind === 'const' && declaration.node.init !== null ? Nodes.unwrap(declaration.node.init) : subject;
    return (
        made.type === 'ArrayExpression' ||
        (made.type === 'CallExpression' && Members.is(sourceCode, made.callee, { Array: ['map', 'filter', 'filterMap', 'sort', 'sortWith', 'range', 'make', 'makeBy', 'fromIterable'] })) ||
        annotation?.type === 'TSArrayType' ||
        annotation?.type === 'TSTupleType' ||
        (annotation?.type === 'TSTypeReference' && annotation.typeName.type === 'Identifier' && (annotation.typeName.name === 'Array' || annotation.typeName.name === 'ReadonlyArray') && !Scopes.binds(sourceCode.getScope(subject), annotation.typeName.name))
    );
};

const edge = (sourceCode: SourceCode, node: ESTree.CallExpression) => {
    const { parent } = node;
    const next = Pipes.next(sourceCode, node);
    const at = next === undefined ? undefined : Pipes.method(sourceCode, next.node, AT);
    const position = Scopes.value(sourceCode, at?.rest[0])?.value;
    const taken = Scopes.value(sourceCode, next?.rest[0])?.value === 1;
    return (parent.type === 'MemberExpression' && parent.object === node && parent.computed && Scopes.value(sourceCode, parent.property)?.value === 0) ||
        position === 0 ||
        Members.is(sourceCode, next?.callee, { Array: ['head', 'headNonEmpty'] }) ||
        (taken && Members.is(sourceCode, next?.callee, { Array: ['take'] }))
        ? 'first'
        : position === -1 || Members.is(sourceCode, next?.callee, { Array: ['last', 'lastNonEmpty'] }) || (taken && Members.is(sourceCode, next?.callee, { Array: ['takeRight'] }))
          ? 'last'
          : undefined;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noTwoPassArray = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a temporary array or copied sort that can be avoided by a single traversal',
    messages: {
        sorted: 'A copied sort only reads its {{edge}} element. Select the extreme in one pass, keeping the {{edge}} item on ties and preserving the empty result',
        twoPass: 'Mapping to `Option` and collecting with `Array.getSomes` walks the list twice. Use `Array.filterMap` with a `Result` mapper',
        iterator: 'The constructor consumes a mapped array once. Pass an iterator with `.map` to it and keep a snapshot where the mapper mutates the source',
    },
    check: {
        CallExpression: (node, { sourceCode }) => {
            const { callee, parent } = node;
            const method = callee.type === 'MemberExpression' && !node.optional && !callee.optional ? Nodes.key(callee) : undefined;
            const mapped = Members.is(sourceCode, callee, { Array: ['map'] }) || (callee.type === 'MemberExpression' && method === 'map' && array(sourceCode, callee.object));
            const flowed = mapped && parent.type === 'CallExpression' && Members.is(sourceCode, parent.callee, { Function: ['flow'] }) ? parent.arguments[parent.arguments.indexOf(node) + 1] : undefined;
            const sorted = Members.is(sourceCode, callee, { Array: ['sort', 'sortBy', 'sortWith'] }) || (callee.type === 'MemberExpression' && method === 'toSorted' && array(sourceCode, callee.object));
            const end = sorted ? edge(sourceCode, node) : undefined;
            return [
                end === undefined ? [] : [{ node, messageId: 'sorted', data: { edge: end } }],
                mapped && [Pipes.next(sourceCode, node)?.callee, flowed].some((step) => Members.is(sourceCode, step, { Array: ['getSomes'] })) ? [{ node, messageId: 'twoPass' }] : [],
            ];
        },
        NewExpression: ({ callee, arguments: [input] }, { sourceCode }) => {
            const mapped = input === undefined ? undefined : Nodes.unwrap(input);
            const mapper = mapped?.type === 'CallExpression' && mapped.arguments.length === 1 ? mapped.arguments[0] : undefined;
            return mapped?.type === 'CallExpression' &&
                !mapped.optional &&
                mapped.callee.type === 'MemberExpression' &&
                !mapped.callee.optional &&
                Nodes.key(mapped.callee) === 'map' &&
                mapped.callee.object.type === 'ArrayExpression' &&
                mapped.callee.object.elements.length === 1 &&
                mapped.callee.object.elements[0]?.type === 'SpreadElement' &&
                mapper?.type === 'ArrowFunctionExpression' &&
                !mapper.async &&
                mapper.params.length <= 2 &&
                mapper.params.every(({ type }) => type !== 'RestElement') &&
                callee.type === 'Identifier' &&
                (callee.name === 'Map' || callee.name === 'Set') &&
                !Scopes.binds(sourceCode.getScope(callee), callee.name)
                ? [{ node: mapped, messageId: 'iterator' }]
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noTwoPassArray };
