import { join } from 'node:path';
import { Declaration } from '@rasm/object-model/declaration';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { Codegen, Effect, Schema } from 'effect';
import { InDesignDeclarations } from '#/declarations.node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeModel = Schema.encodeEffect(Declaration.ModelJson);
const model = () =>
    TypeScriptDeclarations.make({ modules: join(import.meta.dirname, 'node_modules') }).pipe(
        Effect.flatMap(({ load }) => load(InDesignDeclarations)),
        Effect.flatMap((declared) => encodeModel(declared.model())),
        Effect.map((text) => ({ 'object-model.js': `const objectModel = ${Codegen.literal(text)};\n\nexport { objectModel };\n`, 'object-model.d.ts': 'declare const objectModel: string;\n\nexport { objectModel };\n' })),
        Effect.scoped,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { make: model } };
