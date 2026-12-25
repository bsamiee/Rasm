import { Component, UiSchema } from 'effect/ui';
import { CollectionQuery } from '#/collections/query';

// --- [VALUES] --------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Queried: { query: CollectionQuery } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const QueryKey = Object.assign(Component.sharedKey({ name: 'Collection', schema: CollectionQuery, message: Message, receives: ['Queried'] }), { Queried: Message.Queried });

// --- [EXPORTS] -------------------------------------------------------------------------

export { QueryKey };
