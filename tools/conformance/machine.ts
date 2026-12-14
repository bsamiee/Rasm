// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNTIME = /\b(?:sw_vers|hostname|whoami)\b|\bid\s+-un\b|\buname\s+-n\b|\/(?:nix\/store|Users|opt\/homebrew)\//u;
const ENV_VARS: ReadonlySet<string> = new Set([
    'HOME',
    'USER',
    'USERNAME',
    'USERPROFILE',
    'LOGNAME',
    'HOSTNAME',
    'TMPDIR',
    'TEMP',
    'TMP',
    'PWD',
    'OLDPWD',
    'SHELL',
    'PATH',
    'SSH_AUTH_SOCK',
    'SSH_TTY',
    'DISPLAY',
    'XDG_RUNTIME_DIR',
    'TERM_SESSION_ID',
    'ZELLIJ_SESSION_NAME',
    'SHLVL',
    'UID',
    'COMPUTERNAME',
    'APPDATA',
    'LOCALAPPDATA',
    'GITHUB_RUN_ID',
    'GITHUB_RUN_ATTEMPT',
    'RUNNER_TEMP',
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Machine = {
    isLocalEnv: (variable: string): boolean => ENV_VARS.has(variable),
    isLocalRuntime: (command: string): boolean => RUNTIME.test(command),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Machine };
