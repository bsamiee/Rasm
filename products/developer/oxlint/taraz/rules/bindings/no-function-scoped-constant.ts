import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MATCHERS = { Match: ['fn', 'type', 'typeTags'] };
const COMPILED = {
    ...MATCHERS,
    Schema: /^(?:Array|Literals|NonEmptyArray|Record|Struct|StructWithRest|TaggedStruct|TaggedUnion|Tuple|TupleWithRest|Union|asserts|fromJsonString|is|(?:decode|encode)\w*|to[A-Z]\w*)$/u,
    SqlSchema: ['findAll', 'findNonEmpty', 'findOne', 'findOneOption', 'void'],
};
const SCHEMA = { Schema: /./u };
const TRANSFORMS = { Schema: ['decode', 'decodeTo', 'encode', 'encodeKeys', 'encodeTo', 'toTaggedUnion'] };
const INIT = { Effect: ['gen'] };
const LAYERS = { Layer: /./u };
const LAZY = new Set(['memoize', 'suspend']);
const MATCH_OPERATIONS = new Set(['exec', 'test']);
const REGEXP_CALL = ['CallExpression', 'NewExpression'].flatMap((node) => ['name', 'property.name', 'property.value'].map((key) => `${node}[callee.${key}="RegExp"]`)).join(', ');

// --- [OPERATIONS] ----------------------------------------------------------------------

const chained = (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node => {
    const outer = [Nodes.call(node.parent), node.parent].find((holder) => Pipes.steps(sourceCode, holder)[0] === node);
    return outer === undefined || outer === null ? node : chained(sourceCode, outer);
};

const canReuse = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const enclosing = Nodes.closest(node, Nodes.isCallable);
    const opened = enclosing?.parent;
    const holder = opened?.parent;
    const isInit =
        opened?.type === 'CallExpression' &&
        Members.is(sourceCode, opened.callee, INIT) &&
        Nodes.closest(opened, Nodes.isCallable) === undefined &&
        ((holder?.type === 'Property' && Nodes.key(holder) === 'make') || Members.is(sourceCode, Nodes.head(holder), LAYERS) || Members.is(sourceCode, Pipes.next(sourceCode, opened)?.callee, LAYERS));
    return (
        enclosing !== undefined &&
        !isInit &&
        Nodes.closest(node, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && (LAZY.has(Nodes.key(ancestor.callee) ?? '') || (Nodes.contains(ancestor, enclosing) && (Nodes.key(ancestor.callee) === 'mapFields' || Members.is(sourceCode, Nodes.head(ancestor), SCHEMA))))) ===
            undefined &&
        Scopes.isClosed(sourceCode, node)
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noFunctionScopedConstant = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a schema, decoder, query, matcher, or pattern compiled on every call though it reads nothing from its function, outside layer and service construction',
    messages: {
        rebuilt: '`{{name}}` reads nothing from its function and compiles again on each call, bind it at module or init scope',
    },
    check: {
        Program: (_, { sourceCode }) => {
            const found = Members.uses(sourceCode, COMPILED).flatMap((callee) => {
                const call = Nodes.call(callee);
                const isTransform = Members.is(sourceCode, callee, TRANSFORMS);
                const applied = Nodes.call(call);
                const steps = isTransform ? Pipes.steps(sourceCode, call?.parent) : [];
                const position = call === undefined ? -1 : steps.indexOf(call);
                const matched = call !== undefined && Members.is(sourceCode, callee, MATCHERS) ? chained(sourceCode, applied ?? call) : call;
                const node = isTransform ? (applied ?? call) : matched;
                return node === undefined || (isTransform && applied === undefined && position < 1) ? [] : [{ node, callee, preceding: steps.slice(0, position) }];
            });
            const compiled = new Set(found.map(({ node }) => node));
            return found.flatMap(({ node, callee, preceding }) => {
                const isNested = Nodes.closest(node, (ancestor): ancestor is ESTree.Node => compiled.has(ancestor)) !== undefined;
                return isNested || !canReuse(sourceCode, node) || preceding.some((step) => !Scopes.isClosed(sourceCode, step)) ? [] : [{ node, messageId: 'rebuilt', data: { name: sourceCode.getText(callee) } }];
            });
        },
        [REGEXP_CALL]: (node: ESTree.CallExpression | ESTree.NewExpression, { sourceCode }) => {
            const {
                callee,
                arguments: [pattern, flags],
            } = node;
            const options = flags === undefined ? '' : Scopes.value(sourceCode, flags)?.value;
            const declaration = node.parent.type === 'VariableDeclarator' && node.parent.init === node ? node.parent : undefined;
            const uses = declaration === undefined ? [node] : sourceCode.getDeclaredVariables(declaration).flatMap(Scopes.reads);
            const configured = [pattern, flags].some((argument) => argument !== undefined && Nodes.unwrap(argument).type === 'Identifier');
            return configured &&
                typeof options === 'string' &&
                !/[gy]/u.test(options) &&
                typeof Scopes.value(sourceCode, pattern)?.value === 'string' &&
                Scopes.isGlobal(sourceCode, callee, 'RegExp') &&
                canReuse(sourceCode, node) &&
                uses.length > 0 &&
                uses.every((use) => {
                    const { parent } = use;
                    return parent?.type === 'MemberExpression' && parent.object === use && MATCH_OPERATIONS.has(Nodes.key(parent) ?? '') && Nodes.call(parent) !== undefined;
                })
                ? [{ node, messageId: 'rebuilt', data: { name: sourceCode.getText(callee) } }]
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noFunctionScopedConstant };
