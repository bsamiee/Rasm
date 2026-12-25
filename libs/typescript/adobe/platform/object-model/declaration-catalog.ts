import { SearchError } from '@rasm/search/errors';
import { Array, Data, Effect, Filter, type Function, Option, Order, Record } from 'effect';
import { Declaration } from '#/declaration';

// --- [TYPES] ---------------------------------------------------------------------------

class DeclarationCatalog extends Data.Class<{ readonly classes: Record.ReadonlyRecord<string, Function.LazyArg<typeof Declaration.cases.Class.Type>>; readonly enumerations: Record.ReadonlyRecord<string, Function.LazyArg<typeof Declaration.cases.Enumeration.Type>> }> {
    static of(definitions: Iterable<Exclude<typeof Declaration.Type, { readonly _tag: 'Index' }>>) {
        const [enumerations, classes] = Array.partition(definitions, Filter.tagged('Enumeration'));
        return new DeclarationCatalog({ classes: Record.fromIterableWith(classes, (each) => [each.name, () => each]), enumerations: Record.fromIterableWith(enumerations, (each) => [each.name, () => each]) });
    }
    readonly definition = (name: string) => SearchError.single([...Record.toEntries(this.classes), ...Record.toEntries(this.enumerations)], { subject: 'class or enumeration', query: Option.some(name), names: ([key]) => [key] }).pipe(Effect.map(([, read]) => read()));

    get index() {
        return Declaration.cases.Index.make(Record.map({ classes: Record.keys(this.classes), enumerations: Record.keys(this.enumerations) }, Array.sort(Order.String)));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DeclarationCatalog };
