import { Schema } from 'effect';
import { HostContract } from '#/host-contract';

// --- [VALUES] --------------------------------------------------------------------------

const acrobatContract = new HostContract({
    application: 'com.adobe.Acrobat.Pro',
    state: Schema.Struct({ title: Schema.String }),
    open: (app: { readonly activeDocs: readonly Document[]; readonly alert: (message: string, icon: number, type: number) => number; readonly newDoc: () => Document & { disclosed: boolean } }) => {
        const document = app.newDoc();
        const title = 'Contract lots';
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
        { name: 'answers one object for a document read twice', run: (app, { title }) => app.activeDocs.filter(({ info }) => info.Title === title).map((document) => app.activeDocs.filter((other) => other === document).length), expected: () => [1] },
        { name: 'reaches a member of the front document by its bare name', run: () => typeof getField, expected: () => 'function' },
        {
            name: 'keeps a field a script adds to the information of a document',
            run: ({ activeDocs }, { title }) =>
                activeDocs
                    .filter(({ info }) => info.Title === title)
                    .map((document) => {
                        const { info } = document;
                        info.Lot = 'A7';
                        return document.info.Lot;
                    }),
            expected: () => ['A7'],
        },
        {
            name: 'knows the line of the script a call failed on',
            run: ({ activeDocs }, { title }) =>
                activeDocs
                    .filter(({ info }) => info.Title === title)
                    .map((document) => {
                        try {
                            document.getPageBox('Crop', 99);
                            return 'read';
                        } catch (error) {
                            return typeof error === 'object' && error !== null && 'line' in error ? typeof error.line : 'no line';
                        }
                    }),
            expected: () => ['number'],
        },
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

// --- [TYPES] ---------------------------------------------------------------------------

interface Document {
    readonly info: { Title: string; Lot?: string };
    readonly path: string;

    readonly addField: (name: string, type: string, page: number, rect: readonly number[]) => unknown;
    readonly getField: (name: string) => { readonly name: string; readonly type: string };
    readonly getPageBox: (box: string, page: number) => readonly number[];
    readonly closeDoc: (discard?: boolean) => void;
}

declare const getField: Document['getField'];

// --- [EXPORTS] -------------------------------------------------------------------------

export { acrobatContract };
