import { Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const decode = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([Schema.Finite, 'px']));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePixels = (length: string): Option.Option<number> => Option.map(decode(length.trim()), ([value]) => value);

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodePixels };
