import type { ScriptCompiler } from '@rasm/extendscript/script-compiler';
import type { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import type { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import type { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import type { Effect } from 'effect';
import type { Host } from 'effect/net';
import type { AdobeInstallation } from '#/installation';

// --- [TYPES] ---------------------------------------------------------------------------

interface AdobeProduct {
    readonly code: string;
    readonly typescript?: Effect.Effect<Effect.Success<ReturnType<TypeScriptDeclarations['Service']['load']>>, unknown, unknown>;
    readonly declarations?: Effect.Effect<DeclarationCatalog, unknown, unknown> | ((application?: Pick<typeof AdobeInstallation.Application.Type, 'url'>) => Effect.Effect<DeclarationCatalog, unknown, unknown>);
    readonly tools?: (application: typeof AdobeInstallation.Application.Type) => Effect.Effect<Parameters<typeof InterfaceDescription.applyTools>[1], unknown, unknown>;
    readonly script?: { readonly compiler: ScriptCompiler; readonly suite?: string; readonly language?: string };
    readonly server?: { readonly hosts: readonly Host.HostPort[]; readonly path: string; readonly headers?: (application: typeof AdobeInstallation.Application.Type) => Effect.Effect<Readonly<Record<string, string>>, unknown, unknown> };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export type { AdobeProduct };
