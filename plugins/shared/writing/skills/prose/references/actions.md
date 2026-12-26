# [ACTIONS]

Operations a reader takes use their listed verb across a project, in place of the words beside it.

## [01]-[VERBS]

| [INDEX] | [OPERATION]                         | [VERB]                 | [REPLACES]                                                         |
| :-----: | :---------------------------------- | :--------------------- | :----------------------------------------------------------------- |
|  [01]   | Item into a collection              | `add`                  | `put`, `insert` (no position), `include` (reader action)           |
|  [02]   | Item out of a collection, item kept | `remove`               | `take out`, `drop`, `get rid of`                                   |
|  [03]   | Stored data or file out of storage  | `delete`               | `erase`, `wipe`, `purge`, `destroy` (outside a command name)       |
|  [04]   | One item in place of another        | `replace`              | `remove and add`, `swap out`, `switch out`, `substitute`           |
|  [05]   | Same call after a transient failure | `retry`                | `try again`, `reattempt`                                           |
|  [06]   | Command or check after a change     | `rerun`                | `run again`, `re-execute`                                          |
|  [07]   | Process or app, stop then start     | `restart`              | `relaunch`, `reboot`, `reload` (app)                               |
|  [08]   | Page or file content from source    | `reload`               | `refresh` (page), `re-read`                                        |
|  [09]   | Service, session, or process        | `start`, `stop`        | `launch` (service), `kill` (outside a signal), `halt`              |
|  [10]   | Operation in progress               | `cancel`               | `abort` (reader action), `stop` (operation)                        |
|  [11]   | App                                 | `open`, `quit`         | `launch` (app), `close` (app), `exit` (app), `terminate`           |
|  [12]   | Window, document, panel, or page    | `open`, `close`        | `launch` (document), `bring up`, `dismiss` (window)                |
|  [13]   | Configuration value                 | `set`, `unset`         | `configure` (one value), `specify`, `define`, `clear`              |
|  [14]   | Boolean feature or rule             | `enable`, `disable`    | `turn on`, `turn off`, `activate` (feature), `deactivate`          |
|  [15]   | Package, app, or plugin onto a host | `install`, `uninstall` | `deploy` (local), `add` (app)                                      |
|  [16]   | Dependency or app, newer release    | `update`               | `upgrade` (outside a command name), `bump` (dependency)            |
|  [17]   | Account with a service or app       | `sign in`, `sign out`  | `log in` (account), `login` (verb), `authenticate` (reader action) |
|  [18]   | Shell or SSH session on a machine   | `log in`, `log out`    | `login` (verb), `sign in` (shell), `log on`                        |
|  [19]   | Permission                          | `grant`, `revoke`      | `allow access`, `give permission`, `authorize` (reader action)     |
|  [20]   | Interface item                      | `select`               | `pick`, `choose`, `click on` (selection)                           |
|  [21]   | Event the reader waits for          | `wait for`             | `hold on`, `be patient`                                            |

## [02]-[FORMS]

Each action names one operation that resolves its event:
- Actions name verb, object, and any value the reader needs from the event (`retry after <time>`)
- Verb pairs reaching one state become the verb naming it (`stop and start` becomes `restart`)
- Requirements become the action that meets them (`make sure`, `ensure`, `check that`, `verify that` go)
- Alternatives stay when each resolves a different cause and names it
- Persistent failures take the action that fixes them in place of `retry`

## [03]-[PAIRS]

- BEFORE: `"Browser cannot read the image. Remove it and add a new export"`
- AFTER: `"Replace the unreadable image with a new export"`
- WRONG: `"Browser cannot read the image, remove it and add a new export"` (verb pair kept)

- BEFORE: `"Browser lost access to the file. Retry or add it again"` (selecting the file restores access)
- AFTER: `"Select the file again to restore browser access"`
- WRONG: `"Retry the upload"` (access still missing)

- BEFORE: `"Account switching requires the <app> app to be closed"`
- AFTER: `"Quit <app> to switch accounts"` (requirement became action meeting it)

- BEFORE: `"Something went wrong, please try again later"` (response names a rate limit and retry time)
- AFTER: `"Retry after <time> when the <service> rate limit resets"`

- BEFORE: `"Request failed, retry"` (server rejected an expired token)
- AFTER: `"Sign in to <service> again to replace the expired token"`
- WRONG: `"Retry the request with the expired token"` (persistent failure)

- BEFORE: `"Please login to your <service> account to continue"`
- AFTER: `"Sign in to <service> to continue"` (account takes `sign in`, `login` is a noun)
- WRONG: `"Log in to <service> to continue"` (shell session verb on an account)

- KEEP: `"Log in to <server> over SSH as <user>"` (shell session on a machine)
- KEEP: `"If <app> holds <file> open, quit <app>. If the disk is full, free space"` (each alternative names its cause)
- KEEP: `"<file> holds no <section> table"` (no action reader can take)
