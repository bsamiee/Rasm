import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENDS = new Map<number | string, 'first' | 'last'>([
    [0, 'first'],
    [-1, 'last'],
    ['head', 'first'],
    ['headNonEmpty', 'first'],
    ['last', 'last'],
    ['lastNonEmpty', 'last'],
    ['take', 'first'],
    ['takeRight', 'last'],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const array = (sourceCode: SourceCode, source: ESTree.Node) => {
    const subject = Nodes.unwrap(source);
    const declaration = Scopes.definition(Scopes.resolve(sourceCode, subject));
    const annotation = declaration?.name.typeAnnotation?.typeAnnotation;
    const made = declaration?.node.type === 'VariableDeclarator' && declaration.node.parent.type === 'VariableDeclaration' && declaration.node.parent.kind === 'const' && declaration.node.init !== null ? Nodes.unwrap(declaration.node.init) : subject;
    return (
        made.type === 'ArrayExpression' ||
        (made.type === 'CallExpression' && Members.is(sourceCode, made.callee, { Array: ['map', 'filter', 'filterMap', 'sort', 'sortWith', 'range', 'make', 'makeBy', 'fromIterable'] })) ||
        annotation?.type === 'TSArrayType' ||
        annotation?.type === 'TSTupleType' ||
        (annotation?.type === 'TSTypeReference' && annotation.typeName.type === 'Identifier' && (annotation.typeName.name === 'Array' || annotation.typeName.name === 'ReadonlyArray') && !Scopes.binds(sourceCode.getScope(subject), annotation.typeName.name))
    );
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
            const mapped = Members.is(sourceCode, callee, { Array: ['map'] });
            const sorted = Members.is(sourceCode, callee, { Array: ['sort', 'sortBy', 'sortWith'] });
            const copied = sorted || method === 'toSorted';
            const next = mapped || copied || method === 'map' ? Pipes.next(sourceCode, node) : undefined;
            const flowed = mapped && parent.type === 'CallExpression' && Members.is(sourceCode, parent.callee, { Function: ['flow'] }) ? parent.arguments[parent.arguments.indexOf(node) + 1] : undefined;
            const collects = (mapped || method === 'map') && [next?.callee, flowed].some((step) => Members.is(sourceCode, step, { Array: ['getSomes'] }));
            const access = copied && parent.type === 'MemberExpression' && parent.object === node ? parent : undefined;
            const index = access?.computed === true ? Scopes.value(sourceCode, access.property)?.value : undefined;
            const read = Members.of(sourceCode, next?.callee);
            const at = next?.callee === access && Nodes.key(access) === 'at' ? Scopes.value(sourceCode, next?.rest[0])?.value : undefined;
            const select = read?.module === 'Array' && (!['take', 'takeRight'].includes(read.name) || Scopes.value(sourceCode, next?.rest[0])?.value === 1) ? read.name : undefined;
            const position = index ?? at;
            const edge = ENDS.get(typeof position === 'number' ? position : (select ?? ''));
            return [
                edge !== undefined && (sorted || (callee.type === 'MemberExpression' && array(sourceCode, callee.object))) ? [{ node, messageId: 'sorted', data: { edge } }] : [],
                collects && (mapped || (callee.type === 'MemberExpression' && array(sourceCode, callee.object))) ? [{ node, messageId: 'twoPass' }] : [],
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
