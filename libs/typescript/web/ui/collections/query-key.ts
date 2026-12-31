import { Component, UiSchema } from 'effect/ui';
import { CollectionQuery } from '#/collections/query';

// --- [VALUES] --------------------------------------------------------------------------

const fields = { Queried: { query: CollectionQuery } };

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum(fields);

// --- [OPERATIONS] ----------------------------------------------------------------------

const QueryKey = Object.assign(Component.sharedKey({ name: 'Collection', schema: CollectionQuery, message: Message, receives: ['Queried'] }), { fields, Message, Queried: Message.Queried });

// --- [EXPORTS] -------------------------------------------------------------------------

export { QueryKey };
