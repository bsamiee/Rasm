import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import base from '#/tsconfig.base.json' with { type: 'json' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const uxpDeclarations = ({
    module,
    type = `typeof import('${module}')`,
    linked = true,
    types = [],
    ...source
}: {
    readonly module: string;
    readonly root: string;
    readonly type?: string | undefined;
    readonly linked?: boolean | undefined;
    readonly types?: readonly string[] | undefined;
    readonly enumeration?: string | undefined;
}) =>
    TypeScriptDeclarations.use(({ load }) =>
        load({
            ...source,
            lib: base.compilerOptions.lib.filter((name) => name !== 'dom'),
            types: ['@adobe/cc-ext-uxp-types/uxp', ...types],
            preamble: [`declare function require(id: '${module}'): ${type};`, "declare function require(id: 'uxp'): typeof import('uxp');", ...(linked ? ['declare function resolve(specifier: string): unknown;'] : [])].join('\n'),
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { uxpDeclarations };
