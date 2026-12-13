import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Candidate = { readonly node: ESTree.Node; readonly callee: ESTree.Node; readonly preceding?: readonly ESTree.Node[] };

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
const PATTERNS = new Set(['RegExp']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const chained = (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node => {
    const outer = [Nodes.call(node.parent), node.parent].find((holder) => Pipes.steps(sourceCode, holder)[0] === node);
    return outer === undefined || outer === null ? node : chained(sourceCode, outer);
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
            const found: readonly Candidate[] = [
                ...Members.uses(sourceCode, COMPILED).flatMap((callee) => {
                    const call = Nodes.call(callee);
                    const isTransform = Members.is(sourceCode, callee, TRANSFORMS);
                    const applied = Nodes.call(call);
                    const steps = isTransform ? Pipes.steps(sourceCode, call?.parent) : [];
                    const position = call === undefined ? -1 : steps.indexOf(call);
                    return call === undefined || (isTransform && applied === undefined && position < 1) ? [] : [{ node: Members.is(sourceCode, callee, MATCHERS) ? chained(sourceCode, applied ?? call) : isTransform ? (applied ?? call) : call, callee, preceding: steps.slice(0, position) }];
                }),
                ...Scopes.globals(sourceCode, PATTERNS).flatMap((callee) => {
                    const { parent } = callee;
                    return (parent?.type === 'NewExpression' || parent?.type === 'CallExpression') && parent.callee === callee ? [{ node: parent, callee }] : [];
                }),
            ];
            return found.flatMap(({ node, callee, preceding = [] }) => {
                const enclosing = Nodes.closest(node, Nodes.isCallable);
                const isNested = found.some((other) => other.node !== node && Nodes.contains(other.node, node));
                const opened = enclosing?.parent;
                const holder = opened?.parent;
                const isInit =
                    opened?.type === 'CallExpression' &&
                    Members.is(sourceCode, opened.callee, INIT) &&
                    Nodes.closest(opened, Nodes.isCallable) === undefined &&
                    ((holder?.type === 'Property' && Nodes.key(holder) === 'make') || Members.is(sourceCode, Nodes.head(holder), LAYERS) || Members.is(sourceCode, Pipes.next(sourceCode, opened)?.callee, LAYERS));
                const isExempt =
                    enclosing === undefined ||
                    isInit ||
                    Nodes.closest(
                        node,
                        (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && (LAZY.has(Nodes.key(ancestor.callee) ?? '') || (Nodes.contains(ancestor, enclosing) && (Nodes.key(ancestor.callee) === 'mapFields' || Members.is(sourceCode, Nodes.head(ancestor), SCHEMA)))),
                    ) !== undefined;
                return isNested || isExempt || !Scopes.isClosed(sourceCode, node) || preceding.some((step) => !Scopes.isClosed(sourceCode, step)) ? [] : [{ node, messageId: 'rebuilt', data: { name: sourceCode.getText(callee) } }];
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noFunctionScopedConstant };
