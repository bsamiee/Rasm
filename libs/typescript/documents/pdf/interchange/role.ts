import { Schema, SchemaTransformation, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Role = typeof Role.Type;

// --- [MODELS] --------------------------------------------------------------------------

const Standard = Schema.TaggedStruct('Standard', {
    type: Schema.Literals([
        'Document',
        'DocumentFragment',
        'Part',
        'Sect',
        'Div',
        'Aside',
        'NonStruct',
        'P',
        'H',
        'Title',
        'FENote',
        'Sub',
        'Lbl',
        'Span',
        'Em',
        'Strong',
        'Link',
        'Annot',
        'Form',
        'Ruby',
        'RB',
        'RT',
        'RP',
        'Warichu',
        'WT',
        'WP',
        'L',
        'LI',
        'LBody',
        'Table',
        'TR',
        'TH',
        'TD',
        'THead',
        'TBody',
        'TFoot',
        'Caption',
        'Figure',
        'Formula',
        'Artifact',
        'Art',
        'BlockQuote',
        'TOC',
        'TOCI',
        'Index',
        'Private',
        'Quote',
        'Note',
        'Reference',
        'BibEntry',
        'Code',
    ]),
});

const Heading = Schema.TaggedStruct('Heading', { level: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)) });

const Role = Object.assign(Schema.Union([Standard, Heading]).pipe(Schema.toTaggedUnion('_tag')), {
    Name: Schema.Union([
        Standard.fields.type.pipe(Schema.decodeTo(Standard, SchemaTransformation.transform({ decode: (type) => ({ _tag: 'Standard', type }) as const, encode: Struct.get('type') }))),
        Schema.TemplateLiteralParser(['H', Heading.fields.level]).pipe(Schema.decodeTo(Heading, SchemaTransformation.transform({ decode: ([, level]) => ({ _tag: 'Heading', level }) as const, encode: ({ level }) => ['H', level] as const }))),
    ]),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Role };
