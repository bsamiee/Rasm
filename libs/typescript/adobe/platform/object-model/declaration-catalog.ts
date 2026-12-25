import { lookup } from '@rasm/search/lookup';
import { Array, Data, Effect, Filter, type Function, Order, Record } from 'effect';
import { Declaration } from '#/declaration';

// --- [TYPES] ---------------------------------------------------------------------------

class DeclarationCatalog extends Data.Class<{ readonly classes: Record.ReadonlyRecord<string, Function.LazyArg<typeof Declaration.cases.Class.Type>>; readonly enumerations: Record.ReadonlyRecord<string, Function.LazyArg<typeof Declaration.cases.Enumeration.Type>> }> {
    static of(declarations: Iterable<Exclude<typeof Declaration.Type, { readonly _tag: 'Index' }>>) {
        const [enumerations, classes] = Array.partition(declarations, Filter.tagged('Enumeration'));
        return new DeclarationCatalog({ classes: Record.fromIterableWith(classes, (each) => [each.name, () => each]), enumerations: Record.fromIterableWith(enumerations, (each) => [each.name, () => each]) });
    }
    readonly declaration = (name: string) => lookup([...Record.toEntries(this.classes), ...Record.toEntries(this.enumerations)], { subject: 'class or enumeration', name, names: ([key]) => [key] }).pipe(Effect.map(([, read]) => read()));

    get index() {
        return Declaration.cases.Index.make(Record.map({ classes: Record.keys(this.classes), enumerations: Record.keys(this.enumerations) }, Array.sort(Order.String)));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DeclarationCatalog };
