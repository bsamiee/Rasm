import { join } from 'node:path';
import { ObjectModel } from '@rasm/object-model/model';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { uxpDeclarations } from '@rasm/uxp/declarations.node';
import { Codegen, Effect, Schema } from 'effect';
import { INDESIGN_DECLARATIONS } from '#/declarations.node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const model = () =>
    uxpDeclarations(INDESIGN_DECLARATIONS).pipe(
        Effect.flatMap((declarations) => encodeModel(declarations.model())),
        Effect.map((text) => ({ 'object-model.js': `const objectModel = ${Codegen.literal(text)};\n\nexport { objectModel };\n`, 'object-model.d.ts': 'declare const objectModel: string;\n\nexport { objectModel };\n' })),
        Effect.provide(TypeScriptDeclarations.layer({ modules: join(import.meta.dirname, 'node_modules') })),
    );

const encodeModel = Schema.encodeEffect(Schema.fromJsonString(ObjectModel));

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { make: model } };
