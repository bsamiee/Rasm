import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import base from '#/tsconfig.base.json' with { type: 'json' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const uxpDeclarations = ({ module, type = `typeof import('${module}')`, linked = true, types = [], ...source }: Omit<typeof TypeScriptDeclarations.Sources.Type, 'lib' | 'preamble'> & { readonly module: string; readonly type?: string | undefined; readonly linked?: boolean | undefined }) =>
    TypeScriptDeclarations.use(({ load }) =>
        load({
            ...source,
            lib: base.compilerOptions.lib.filter((name) => name !== 'dom'),
            types: ['@adobe/cc-ext-uxp-types/uxp', ...types],
            preamble: [
                `declare function require(id: '${module}'): ${type};`,
                "declare function require(id: 'uxp'): typeof import('uxp');",
                "declare module 'uxp' { namespace storage { const localFileSystem: FileSystemProvider; } }",
                'declare const performance: { readonly timeOrigin: number; now(): number };',
                ...(linked ? ['declare function resolve(specifier: string): any;'] : []),
            ].join('\n'),
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { uxpDeclarations };
