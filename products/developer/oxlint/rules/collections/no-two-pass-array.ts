import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Pass = {
    readonly first: Readonly<Record<string, readonly string[]>>;
    readonly native: ReadonlySet<string>;
    readonly follows: (sourceCode: SourceCode, node: ESTree.Node, next: ReturnType<typeof Pipes.next>) => boolean;
    readonly messageId: 'sorted' | 'twoPass';
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const AT = new Set(['at']);
const ENDS = new Set<unknown>([0, -1]);
const PASSES: readonly Pass[] = [
    {
        first: { Array: ['sort', 'sortBy', 'sortWith'] },
        native: new Set(['sort', 'toSorted']),
        follows: (sourceCode, node, next) => {
            const { parent } = node;
            const at = next === undefined ? undefined : Pipes.method(sourceCode, next.node, AT);
            return (
                (parent?.type === 'MemberExpression' && parent.object === node && parent.computed && Scopes.value(sourceCode, parent.property)?.value === 0) ||
                (at !== undefined && ENDS.has(Scopes.value(sourceCode, at.rest[0])?.value)) ||
                (Members.is(sourceCode, next?.callee, { Array: ['take', 'takeRight'] }) && Scopes.value(sourceCode, next?.rest[0])?.value === 1) ||
                Members.is(sourceCode, next?.callee, { Array: ['head', 'headNonEmpty', 'last', 'lastNonEmpty'] })
            );
        },
        messageId: 'sorted',
    },
    {
        first: { Array: ['map'] },
        native: new Set(['map']),
        follows: (sourceCode, node, next) => {
            const { parent } = node;
            const flowed = parent?.type === 'CallExpression' && Members.is(sourceCode, parent.callee, { Function: ['flow'] }) ? parent.arguments[parent.arguments.findIndex((argument) => argument === node) + 1] : undefined;
            return [next?.callee, flowed].some((step) => Members.is(sourceCode, step, { Array: ['getSomes'] }));
        },
        messageId: 'twoPass',
    },
];

// --- [COMPOSITION] ---------------------------------------------------------------------

const noTwoPassArray = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report two passes over a list where one `Array` member makes one pass',
    messages: {
        sorted: 'The list is sorted to read one end of it, read that end in one pass with `Array.min` or `Array.max` and the same order',
        twoPass: 'Mapping to `Option` and collecting with `Array.getSomes` walks the list twice, fuse both steps into `Array.filterMap` with a mapper returning `Result.succeed` or `Result.failVoid`',
    },
    check: {
        CallExpression: (node, { sourceCode }) =>
            PASSES.flatMap(({ first, native, follows, messageId }) =>
                (Members.is(sourceCode, node.callee, first) || Pipes.method(sourceCode, node, native) !== undefined) && follows(sourceCode, node, Pipes.next(sourceCode, node)) ? [{ node, messageId }] : [],
            ),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noTwoPassArray };
