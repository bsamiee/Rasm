import { HostCases } from '@rasm/testing/adobe/host-cases';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Document {
    readonly info: { Title: string };
    readonly path: string;
    readonly addField: (name: string, type: string, page: number, rect: readonly number[]) => unknown;
    readonly getField: (name: string) => { readonly name: string; readonly type: string };
    readonly closeDoc: (discard?: boolean) => void;
}

// --- [FIXTURES] ------------------------------------------------------------------------

const conformance = new HostCases({
    application: 'com.adobe.Acrobat.Pro',
    state: Schema.Struct({ title: Schema.String }),
    open: (app: { readonly activeDocs: readonly Document[]; readonly alert: (message: string, icon: number, type: number) => number; readonly newDoc: () => Document & { disclosed: boolean } }) => {
        const document = app.newDoc();
        const title = 'Conformance lots';
        document.info.Title = title;
        document.disclosed = true;
        document.addField('Lot', 'text', 0, [72, 740, 280, 716]);
        return { title };
    },
    close: ({ activeDocs }, { title }) => {
        activeDocs
            .filter(({ info }) => info.Title === title)
            .forEach((document) => {
                document.closeDoc(true);
            });
    },
    cases: [
        { name: 'answers an alert as its cancelled dialog does, with no dialog shown', run: ({ alert }) => alert('Save changes?', 0, 2), expected: () => 3 },
        { name: 'reads a field of an open document by its name', run: ({ activeDocs }, { title }) => activeDocs.filter(({ info }) => info.Title === title).map((document) => [document.getField('Lot').name, document.getField('Lot').type]), expected: () => [['Lot', 'text']] },
        { name: 'answers one object for a document read twice', run: (app, { title }) => app.activeDocs.filter(({ info }) => info.Title === title).map((document) => app.activeDocs.filter((held) => held === document).length), expected: () => [1] },
        {
            name: 'refuses to close a changed document whose changes nobody discards, and keeps it open',
            run: ({ activeDocs }, { title }) =>
                activeDocs
                    .filter(({ info }) => info.Title === title)
                    .map((document) => {
                        try {
                            document.closeDoc();
                            return 'closed';
                        } catch {
                            return [typeof document.path, document.info.Title === title];
                        }
                    }),
            expected: () => [['string', true]],
        },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { conformance };
