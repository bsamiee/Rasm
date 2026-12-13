import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROVIDERS = { Layer: ['effect', 'sync', 'succeed'], Effect: ['provideService', 'provideServiceEffect'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferServiceLayer = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Keep construction of a service with its owning layer',
    messages: { layer: 'Export the layer from the module owning {{name}} and provide it at the composition root' },
    check: {
        Program: (_, { sourceCode, filename }) =>
            /\.(?:test|spec)\.[cm]?[jt]sx?$/u.test(filename)
                ? []
                : Members.uses(sourceCode, PROVIDERS)
                      .filter((member) => Members.isCore(sourceCode, member, PROVIDERS))
                      .flatMap((member) => {
                          const call = Nodes.call(member);
                          const value = call?.arguments.length === 1 ? Nodes.call(call)?.arguments[0] : call?.arguments.at(-1);
                          const lazy = Members.of(sourceCode, member)?.name === 'sync';
                          const factory = value?.type === 'CallExpression' ? value.callee : undefined;
                          const constructor = lazy ? value : factory;
                          const specifier = constructor?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, constructor))?.node : undefined;
                          const imported = specifier?.type === 'ImportSpecifier' ? specifier : undefined;
                          const name = imported === undefined ? undefined : Exports.name(imported.imported);
                          return constructor !== undefined && imported?.parent.type === 'ImportDeclaration' && name !== undefined && /^make[A-Z]/u.test(name) && /^(?:\.\.?|#)\//u.test(imported.parent.source.value) ? [{ node: constructor, messageId: 'layer', data: { name } }] : [];
                      }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferServiceLayer };
