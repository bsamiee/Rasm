// --- [CONSTANTS] -----------------------------------------------------------------------

globalThis.JOB_TYPE = {
    label: 'Darkroom Render Queue',
    settings: [
        { key: 'copy', required: true, subtype: 'file_path', type: 'string' },
        { key: 'arguments', required: true, type: 'string', visible: 'hidden' },
    ],
};

// --- [COMPOSITION] ---------------------------------------------------------------------

globalThis.compileJob = (job) => {
    const task = author.Task(job.name, 'rhino');
    task.addCommand(
        author.Command('exec', {
            args: [job.settings.copy, ...JSON.parse(job.settings.arguments)],
            exe: '{rhino}',
        }),
    );
    job.addTask(task);
};
