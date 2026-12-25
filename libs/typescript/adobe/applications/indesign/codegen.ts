import { join } from 'node:path';
import { Declaration } from '@rasm/object-model/declaration';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { Codegen, Effect, Schema } from 'effect';
import { inDesignDeclarations } from '#/declarations.node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeModel = Schema.encodeEffect(Declaration.ModelJson);
const model = () =>
    inDesignDeclarations.pipe(
        Effect.flatMap((declared) => encodeModel(declared.model())),
        Effect.map((text) => ({ 'object-model.js': `const objectModel = ${Codegen.literal(text)};\n\nexport { objectModel };\n`, 'object-model.d.ts': 'declare const objectModel: string;\n\nexport { objectModel };\n' })),
        Effect.provide(TypeScriptDeclarations.layer({ modules: join(import.meta.dirname, 'node_modules') })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { make: model } };
