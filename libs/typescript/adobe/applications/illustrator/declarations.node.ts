import { ExtendScriptDeclarations } from '@rasm/extendscript/declarations';
import { Array, Cause, Effect, FileSystem, Option, Order, Path, String } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const IllustratorDeclarations = {
    read: Effect.fnUntraced(function* (core: Parameters<typeof ExtendScriptDeclarations.read>[1], dictionaries: string = '/Library/Application Support/Adobe/Scripting Dictionaries CC') {
        const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const installed = Array.filter(yield* files.readDirectory(dictionaries), String.startsWith('Illustrator'));
        const newest = yield* Effect.fromOption(Option.map(Option.liftPredicate(installed, Array.isArrayNonEmpty), Array.max(Order.String)), () => new Cause.NoSuchElementError(`No Illustrator folder under ${dictionaries}: only an Illustrator release installs one`));
        return yield* ExtendScriptDeclarations.read(yield* files.readFileString(path.join(dictionaries, newest, 'omv.xml')), core);
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { IllustratorDeclarations };
