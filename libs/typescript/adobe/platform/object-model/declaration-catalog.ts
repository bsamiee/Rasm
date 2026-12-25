import { lookup } from '@rasm/search/lookup';
import { Array, Effect, Filter, type Function, Order, Record } from 'effect';
import { Declaration } from '#/declaration';

// --- [TYPES] ---------------------------------------------------------------------------

class DeclarationCatalog {
    readonly read: Function.LazyArg<{ readonly classes: Record.ReadonlyRecord<string, Function.LazyArg<typeof Declaration.cases.Class.Type>>; readonly enumerations: Record.ReadonlyRecord<string, Function.LazyArg<typeof Declaration.cases.Enumeration.Type>> }>;

    constructor(read: DeclarationCatalog['read']) {
        this.read = read;
    }

    static of(declarations: Iterable<Exclude<typeof Declaration.Type, { readonly _tag: 'Index' }>>) {
        const [enumerations, classes] = Array.partition(declarations, Filter.tagged('Enumeration'));
        const declarationsByName = { classes: Record.fromIterableWith(classes, (each) => [each.name, () => each]), enumerations: Record.fromIterableWith(enumerations, (each) => [each.name, () => each]) };
        return new DeclarationCatalog(() => declarationsByName);
    }

    readonly declaration = (name: string) => {
        const { classes, enumerations } = this.read();
        return Effect.map(lookup([...Record.toEntries(classes), ...Record.toEntries(enumerations)], { subject: 'class or enumeration', name, names: ([key]) => [key] }), ([, read]) => read());
    };

    get index() {
        const { classes, enumerations } = this.read();
        return Declaration.cases.Index.make(Record.map({ classes: Record.keys(classes), enumerations: Record.keys(enumerations) }, Array.sort(Order.String)));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DeclarationCatalog };
