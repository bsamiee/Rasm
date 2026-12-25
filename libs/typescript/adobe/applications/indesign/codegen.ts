import { join } from 'node:path';
import { Declaration } from '@rasm/object-model/declaration';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { Codegen, Effect, Schema, Struct } from 'effect';
import { InDesignDeclarations } from '#/declarations.node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeModel = Schema.encodeEffect(Declaration.ModelJson);
const model = () =>
    TypeScriptDeclarations.open(join(import.meta.dirname, 'node_modules')).pipe(
        Effect.flatMap(({ load }) => load(InDesignDeclarations)),
        Effect.flatMap(Struct.get('model')),
        Effect.flatMap(encodeModel),
        Effect.map((text) => `const objectModel: string = ${Codegen.literal(text)};\n\nexport { objectModel };\n`),
        Effect.scoped,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export default { 'dist/object-model.ts': { make: model } };
