import type { ProgramRow, Table } from '@rasm/agent-policy/policy';
import { Option, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HELP_FLAGS = ['-h', '--help'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const passHelp = (row: ProgramRow): ProgramRow => {
    if ('decide' in row) {
        return { ...row, decide: (invocation, call) => (invocation.has(...HELP_FLAGS) ? [] : row.decide(invocation, call)) };
    }
    return 'deny' in row ? { ...row, unless: [...(row.unless ?? []), ...HELP_FLAGS] } : row;
};

// --- [RULES] ---------------------------------------------------------------------------

const git: Table = Record.map<string, ProgramRow, ProgramRow>(
    {
        'git.worktree.second': { program: 'git', path: ['worktree', 'add'], when: ['-f', '--force'], deny: 'gives a branch a second worktree', values: { instead: 'work in the worktree `git worktree list` shows for that branch' } },
        'git.worktree.remove': { program: 'git', path: ['worktree', 'remove'], when: ['-f', '--force'], deny: 'deletes a worktree with its uncommitted edits', values: { instead: 'commit or move its edits, then run `git worktree remove` without --force' } },
        'git.reflog.delete': {
            program: 'git',
            path: ['reflog'],
            decide: (invocation) => (['delete', 'drop', 'expire'].includes(invocation.path[1] ?? Option.getOrElse(invocation.operand(), () => '')) ? [{ subject: 'git reflog delete or expire', deny: 'erases the record that recovers lost commits', values: { instead: 'leave the reflog intact' } }] : []),
        },
    },
    passHelp,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { git };
