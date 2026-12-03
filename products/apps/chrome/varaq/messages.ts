import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Released = Schema.TaggedStruct('Released', { key: Schema.String }).annotate({ description: 'Release of the held shortcut, from the page under the press to the worker and the switcher' });
const Ready = Schema.TaggedStruct('Ready', { key: Schema.String }).annotate({ description: 'Switcher asking the worker for the opening its key names' });
const Opened = Schema.TaggedStruct('Opened', { by: Schema.Int, held: Schema.Boolean }).annotate({ description: 'Opening handed to the switcher that asked for it: the cards stepped so far, and whether a shortcut is held' });
const Step = Schema.TaggedStruct('Step', { by: Schema.Int }).annotate({ description: 'Press of the shortcut while a switcher is open, from the worker, answered by whether the switcher took it' });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Opened, Ready, Released, Step };
