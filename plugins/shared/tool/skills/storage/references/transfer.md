# [TRANSFER]

Copies and moves between Mac disks, VPS machines, guests, and cloud drives, each previewed, run, and compared over the same paths and filters.

## [01]-[ROUTES]

Each pair takes one command, a source's trailing slash selecting its contents and pulls swapping the operands:

| [INDEX] | [PAIR]                | [COMMAND]                                         |
| :-----: | :-------------------- | :------------------------------------------------ |
|  [01]   | Same APFS volume      | `cp -cpR <src> <dst>`                             |
|  [02]   | Mac disks             | `rsync -aHAXNS <src>/ <dst>/`                     |
|  [03]   | Mac and VPS           | `rsync -aHXS <src>/ <host>:<dst>/`                |
|  [04]   | Linux guest and Mac   | `rsync -aHXS <guest>:<src>/ <dst>/`               |
|  [05]   | Cloud drive           | `rclone copy <src> <remote>:<dst>`                |
|  [06]   | MEGA outside `~/MEGA` | `mega-put -c <src> <dst>`, `mega-get <src> <dst>` |

- Spell archive mode `-a`, as a `~/.popt` line (`rsync alias -a -a --exclude=<folder>/`) adds excludes such as File Provider folders to `-a` alone
- `<host>` and `<guest>` are SSH config aliases, a shared connection (`ControlMaster`) carrying every call of a session
- Guests with a read-only Mac mount and a tmpfs root lose results at their stop, so results leave by route [04] first
- Windows guests read the Mac's shared folders as `\\Mac\<folder>`, so files reach them through a Mac copy into a shared folder
- Windows-local copies run `prlctl exec <vm> --current-user robocopy \\Mac\<folder> <dst> /E`, previewed with `/L`, exit codes below 8 meaning success
- Cloud drives take their account's remote from `rclone listremotes --long` in place of a `~/Library/CloudStorage` path
- Reads of a file `stat -f %Sf` marks `dataless` download it, so iCloud Drive copies download each file and `references/cloud.md` frees them
- `~/MEGA` takes route [02], MEGAsync uploading it
- Cloud browsing runs `rclone nfsmount <remote>:<path> <dir> --read-only --daemon`, `diskutil unmount force <dir>` after, which ends the daemon

## [02]-[STEPS]

1. Preview: rsync adds `-ni` and rclone `--dry-run --combined -`, `*deleting` and `-` lines marking destination-only files
2. Copy: the previewed command without its preview flags, `--info=progress2` or `-P` printing progress
3. Compare: `rsync <flags> -cni <src>/ <dst>/` prints nothing, or `rclone check <src> <dst> --combined -` exits 0
4. Move: deletion of the source once step 3 passes, destination-only files reported apart

Comparisons take these forms:
- Destination holding its own files -> `rclone check --one-way`, rsync listing them only under `--delete`
- Mirrors -> rsync `--delete` or `rclone sync`, step 1 listing each deletion
- No common hash in `rclone backend features <remote>:` -> `rclone check --download` scoped to those paths, as it downloads both sides
