// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNTIME = /\b(?:hostname|sw_vers|whoami)\b|\bid\s+-un\b|\buname\s+-n\b|\/(?:Users|opt\/homebrew)\//v;
const STORE_PATH = /^\/nix\/store\/[0-9a-df-np-sv-z]{32}-[^\/]+(?:\/|$)/v;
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

const Machine = { isLocalEnv: (variable: string): boolean => ENV_VARS.has(variable), isLocalRuntime: (command: string): boolean => RUNTIME.test(command), isStorePath: (path: string): boolean => STORE_PATH.test(path) } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Machine };
