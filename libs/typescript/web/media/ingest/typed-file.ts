import { Option } from 'effect';
import { Mime } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const typedFile = (source: File) =>
    Option.match(source.type === '' ? Mime.getType(source.name) : Option.none(), { onNone: () => source, onSome: (type) => new File([source], source.name, { type, lastModified: source.lastModified }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { typedFile };
