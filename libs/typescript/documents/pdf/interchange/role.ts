import { Schema, SchemaTransformation, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Kinds = Schema.TaggedUnion({
    Standard: {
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
    },
    Heading: { level: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)) },
});

type Role = typeof Role.Type;

const Role = Object.assign(Kinds, {
    Name: Schema.Union([
        Kinds.cases.Standard.fields.type.pipe(Schema.decodeTo(Kinds.cases.Standard, SchemaTransformation.transform({ decode: (type) => ({ _tag: 'Standard', type }) as const, encode: Struct.get('type') }))),
        Schema.TemplateLiteralParser(['H', Kinds.cases.Heading.fields.level]).pipe(Schema.decodeTo(Kinds.cases.Heading, SchemaTransformation.transform({ decode: ([, level]) => ({ _tag: 'Heading', level }) as const, encode: ({ level }) => ['H', level] as const }))),
    ]),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Role };
