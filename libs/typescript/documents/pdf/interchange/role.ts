import { Option, Schema, Tuple } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Level = Schema.Int.check(Schema.isGreaterThan(0));

type Role = typeof Role.Type;
const Role = Object.assign(
    Schema.Union([
        Schema.Literals([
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
        Schema.TemplateLiteral(['H', Level]),
    ]),
    { level: (role: string): Option.Option<number> => Option.map(decodeHeading(role), Tuple.get(1)) },
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeHeading = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['H', Level]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Role };
