import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONSTRUCTORS = { Effect: ['cached'], Cache: ['make', 'makeWith'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const noSingleReadCache = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a newly created cache that has one immediate read and cannot serve another request',
    messages: { single: 'This cache is created and read once in the same execution. Run the lookup directly, or acquire the cache where repeated reads can share it' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, CONSTRUCTORS).flatMap((named) => {
                const built = Nodes.call(named) ?? named;
                const isCachedEffect = Members.is(sourceCode, named, { Effect: ['cached'] });
                const next = Pipes.next(sourceCode, built);
                const result = Pipes.result(sourceCode, built);
                const declaration = result.parent?.type === 'YieldExpression' ? result.parent.parent : null;
                const variable = declaration?.type === 'VariableDeclarator' && declaration.id.type === 'Identifier' && declaration.parent.type === 'VariableDeclaration' && declaration.parent.kind === 'const' ? sourceCode.getDeclaredVariables(declaration)[0] : undefined;
                const reads = variable?.references.filter((reference) => reference.isRead()) ?? [];
                const use = reads.length === 1 ? reads[0]?.identifier : undefined;
                const get = use === undefined || isCachedEffect ? undefined : Pipes.next(sourceCode, use);
                const lookedUp = get !== undefined && Members.is(sourceCode, get.callee, { Cache: ['get'] }) ? Pipes.result(sourceCode, get.node) : undefined;
                const execution = isCachedEffect ? use : lookedUp;
                const inBlock = declaration === null ? undefined : Nodes.closest(declaration, Nodes.is('BlockStatement'));
                const statement = execution?.parent?.type === 'YieldExpression' ? execution.parent.parent : undefined;
                const once = inBlock !== undefined && (((statement?.type === 'ReturnStatement' || statement?.type === 'ExpressionStatement') && statement.parent === inBlock) || (statement?.type === 'VariableDeclarator' && statement.parent.parent === inBlock));
                return once || (isCachedEffect && Members.is(sourceCode, next?.callee, { Effect: ['flatten'] })) ? [{ node: built, messageId: 'single' }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noSingleReadCache };
