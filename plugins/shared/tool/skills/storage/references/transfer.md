# [TRANSFER]

Copies and moves run their preview, copy, and comparison over the same paths and filters.

## [01]-[ROUTES]

Each pair takes one command, a source's trailing slash selecting its contents and pulls swapping the operands:

| [INDEX] | [PAIR]                | [COMMAND]                                         |
| :-----: | :-------------------- | :------------------------------------------------ |
|  [01]   | Same APFS volume      | `/bin/cp -cpR <src> <dst>`                        |
|  [02]   | Mac disks             | `rsync -aHAXNS <src>/ <dst>/`                     |
|  [03]   | Mac and host          | `rsync -aHXS <src>/ <host>:<dst>/`                |
|  [04]   | Linux guest and Mac   | `rsync -aHXS <guest>:<src>/ <dst>/`               |
|  [05]   | Cloud drive           | `rclone copy <src> <remote>:<dst>`                |
|  [06]   | MEGA, unsynced folder | `mega-put -c <src> <dst>`, `mega-get <src> <dst>` |

- Archive mode is spelled `-a`, as a `~/.popt` alias (`rsync alias -a -a --exclude=<folder>/`) adds its excludes to that flag alone
- `<host>` and `<guest>` are SSH config aliases, a shared connection (`ControlMaster`) carrying every call of a session
- Guests with a read-only Mac mount and a tmpfs root lose results at their stop, so results leave by route [04] first
- Windows guests read the Mac's shared folders as `\\Mac\<folder>`, so files reach them through a Mac copy into a shared folder
- Windows copies run `prlctl exec <vm> --current-user robocopy \\Mac\<folder> <dst> /E`, `/L` previewing and exit codes below 8 succeeding
- Cloud drives take their account's remote from `rclone listremotes --long` in place of a `~/Library/CloudStorage` path
- On macOS, `/usr/bin/stat -f %Sf <path>` identifies `dataless` files. Reading one downloads a local copy that stays until eviction
- Folders a sync client watches take route [02], the client uploading them
- Cloud browsing runs `rclone nfsmount <remote>:<path> <dir> --read-only --daemon`, and `diskutil unmount force <dir>` ends its daemon

## [02]-[STEPS]

1. Preview: rsync adds `-ni` and rclone `--dry-run --combined -`, `*deleting` and `-` lines marking destination-only files
2. Copy: the previewed command without its preview flags, `--info=progress2` or `-P` printing progress
3. Compare: `rsync <flags> -cni <src>/ <dst>/` prints nothing, or `rclone check <src> <dst> --combined -` exits 0
4. Move: deletion of the source once step 3 passes, destination-only files reported apart

Comparisons take these forms:
- Destination holding its own files -> `rclone check --one-way`, rsync listing them only under `--delete`
- Mirrors -> rsync `--delete` or `rclone sync`, step 1 listing each deletion
- No common hash in `rclone backend features <remote>:` -> `rclone check --download` over those paths alone, as it downloads both sides
