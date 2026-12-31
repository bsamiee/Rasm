import { join } from 'node:path';
import { IconComposer } from '@rasm/iconography/formats/icon-composer';
import { Effect, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    documents: Schema.Array(Schema.String),
    masters: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('icons'))),
    stem: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('mark'))),
    ...IconComposer.Options.fields,
    extent: IconComposer.Options.fields.extent.pipe(Schema.withDecodingDefaultKey(Effect.succeed(528))),
    stroke: IconComposer.Options.fields.stroke.pipe(Schema.withDecodingDefaultKey(Effect.succeed(3 / 32))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = Schema.decodeUnknownSync(Options);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const createIcons = (input: unknown) => {
    const { documents, masters, stem, ...options } = decodeOptions(input);
    return Record.fromIterableWith(documents, (document) => [
        `{workspaceRoot}/${document}`,
        {
            sources: { folder: { file: masters } },
            make: ({ folder }: { readonly folder: string }) =>
                Effect.promise(() => Promise.all([import('@rasm/iconography/family'), import('@rasm/iconography/rendering/resvg.node')])).pipe(
                    Effect.flatMap(([{ IconFamily }, { Resvg }]) =>
                        IconFamily.load(join(folder, `${stem}.svg`)).pipe(
                            Effect.flatMap((icon) => IconComposer.create(icon, options)),
                            Effect.map((composer) => composer.files()),
                            Effect.provide(Resvg.layer()),
                        ),
                    ),
                ),
        },
    ]);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default createIcons;
