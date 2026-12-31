import type { Action, premierepro, Sequence } from '@adobe/premierepro';
import type uxp from 'adobe:uxp';
import { Schema } from 'effect';
import { HostContract } from '#/host-contract';

// --- [TYPES] ---------------------------------------------------------------------------

declare const require: (id: 'uxp') => typeof uxp;
declare const resolve: (specifier: string) => Sequence;

// --- [FIXTURES] ------------------------------------------------------------------------

const premiereProContract = new HostContract({
    application: 'PPRO',
    module: 'premierepro',
    state: Schema.Struct({ project: Schema.String, sequence: Schema.String }),
    open: async ({ Project }: premierepro) => {
        const folder = await require('uxp').storage.localFileSystem.getTemporaryFolder();
        const project = await Project.createProject(`${folder.nativePath}/Contract ${performance.now()}.prproj`);
        const sequence = await project.createSequence('Contract');
        return { project: project.guid.toString(), sequence: sequence.guid.toString() };
    },
    close: async ({ Project, Guid }, { project, sequence }) => {
        const opened = Project.getProject(Guid.fromString(project));
        await opened.closeSequence(resolve(`/project/sequence[@guid="${sequence}"]`));
        return opened.close();
    },
    cases: [
        { name: 'resolves a sequence of the active project by its guid as text', run: (_, { sequence }) => resolve(`/project/sequence[@guid="${sequence}"]`).guid.toString(), expected: ({ sequence }) => sequence },
        {
            name: 'lists the sequences of every open project, the active one included',
            run: async ({ Project }, { sequence }) => {
                const sequences = await Promise.all(Project.getOpenProjects().map((project) => project.getSequences()));
                return sequences.flat().some(({ guid }) => guid.toString() === sequence);
            },
            expected: () => true,
        },
        {
            name: 'answers the player position in seconds and a frame size above zero',
            run: async (_, { sequence }) => {
                const sequenceObject = resolve(`/project/sequence[@guid="${sequence}"]`);
                const [{ seconds }, { width, height }] = await Promise.all([sequenceObject.getPlayerPosition(), sequenceObject.getFrameSize()]);
                return [typeof seconds, width > 0, height > 0];
            },
            expected: () => ['number', true, true],
        },
        {
            name: 'declines an action made under an earlier lock, takes one made under its own, and answers that it ran the transaction',
            run: async ({ Project }) => {
                const project = await Project.getActiveProject();
                const root = await project.getRootItem();
                const earlierActions: readonly Action[] = [];
                const answers: { readonly earlier?: boolean; readonly current?: boolean; readonly executed?: boolean } = {};
                project.lockedAccess(() => {
                    Object.assign(earlierActions, [root.createBinAction('Earlier', true)]);
                });
                project.lockedAccess(() => {
                    const current = root.createBinAction('Current', true);
                    const executed = project.executeTransaction((compound) => {
                        Object.assign(answers, { earlier: compound.addAction(earlierActions[0] ?? current), current: compound.addAction(current) });
                    }, 'Contract');
                    Object.assign(answers, { executed });
                });
                return answers;
            },
            expected: () => ({ earlier: false, current: true, executed: true }),
        },
        {
            name: 'holds each project and sequence event as text, which the typings declare as numbers',
            run: ({ Constants: { ProjectEvent, SequenceEvent } }) => [ProjectEvent.OPENED, ProjectEvent.ACTIVATED, ProjectEvent.CLOSED, SequenceEvent.ACTIVATED, SequenceEvent.CLOSED].map((name) => typeof name),
            expected: () => ['string', 'string', 'string', 'string', 'string'],
        },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { premiereProContract };
