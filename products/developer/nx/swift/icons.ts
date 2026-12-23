import { IconComposer } from '@rasm/iconography/platforms/apple';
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

// --- [EXPORTS] -------------------------------------------------------------------------

export default (stated: unknown) => {
    const { documents, masters, stem, ...options } = decodeOptions(stated);
    return Record.fromIterableWith(documents, (document) => [
        `{workspaceRoot}/${document}`,
        { sources: { folder: { file: masters } }, make: ({ folder }: { readonly folder: string }) => Effect.promise(() => import('@rasm/iconography/platforms/apple.node')).pipe(Effect.flatMap(({ AppleIcons }) => AppleIcons.files({ iconsDir: folder, stem, ...options }))) },
    ]);
};
