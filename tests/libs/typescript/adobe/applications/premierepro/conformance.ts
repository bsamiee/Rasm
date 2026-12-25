import type { Action, premierepro, Sequence } from '@adobe/premierepro';
import { HostCases } from '@rasm/testing/adobe/host-cases';
import type uxp from 'adobe:uxp';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

declare const require: (id: 'uxp') => typeof uxp;
declare const resolve: (specifier: string) => Sequence;

// --- [FIXTURES] ------------------------------------------------------------------------

const conformance = new HostCases({
    application: 'PPRO',
    module: 'premierepro',
    state: Schema.Struct({ project: Schema.String, sequence: Schema.String }),
    open: async ({ Project }: premierepro) => {
        const folder = await require('uxp').storage.localFileSystem.getTemporaryFolder();
        const project = await Project.createProject(`${folder.nativePath}/Conformance ${performance.now()}.prproj`);
        const sequence = await project.createSequence('Conformance');
        return { project: project.guid.toString(), sequence: sequence.guid.toString() };
    },
    close: async ({ Project }, { project }) =>
        Project.getOpenProjects()
            .find(({ guid }) => guid.toString() === project)
            ?.close(),
    cases: [
        { name: 'resolves a sequence of the active project by its guid as text', run: (_, { sequence }) => resolve(`/project/sequence[@guid="${sequence}"]`).guid.toString(), expected: ({ sequence }) => sequence },
        {
            name: 'answers the player position in seconds and a frame size above zero',
            run: async (_, { sequence }) => {
                const held = resolve(`/project/sequence[@guid="${sequence}"]`);
                const [{ seconds }, { width, height }] = await Promise.all([held.getPlayerPosition(), held.getFrameSize()]);
                return [typeof seconds, width > 0, height > 0];
            },
            expected: () => ['number', true, true],
        },
        {
            name: 'declines an action made under an earlier lock, and takes one made under its own',
            run: async ({ Project }) => {
                const project = await Project.getActiveProject();
                const root = await project.getRootItem();
                const made: { readonly earlier?: Action } = {};
                const answers: { readonly earlier?: boolean; readonly current?: boolean } = {};
                project.lockedAccess(() => {
                    Object.assign(made, { earlier: root.createBinAction('Earlier', true) });
                });
                project.lockedAccess(() => {
                    const current = root.createBinAction('Current', true);
                    project.executeTransaction((compound) => {
                        Object.assign(answers, { earlier: compound.addAction(made.earlier ?? current), current: compound.addAction(current) });
                    }, 'Conformance');
                });
                return answers;
            },
            expected: () => ({ earlier: false, current: true }),
        },
        {
            name: 'holds each project and sequence event as text, which the typings declare as numbers',
            run: ({ Constants: { ProjectEvent, SequenceEvent } }) => [ProjectEvent.OPENED, ProjectEvent.ACTIVATED, ProjectEvent.CLOSED, SequenceEvent.ACTIVATED, SequenceEvent.CLOSED].map((name) => typeof name),
            expected: () => ['string', 'string', 'string', 'string', 'string'],
        },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { conformance };
