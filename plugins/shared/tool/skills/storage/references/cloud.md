# [CLOUD]

Cloud drives and rclone remotes report their own sizes, and `SKILL.md` steps and clean order hold for them:
- Local copies (`~/Library/CloudStorage/<provider>-<account>`, `~/Library/Mobile Documents`) take the walk
- Baselines are quota bytes (`rclone about` `used`, Drive `usage`), read again after each clean
- Use `tool:google` for choosing a Google account

## [01]-[MEASURE]

Reads go out as parallel calls in one message, each listing alone in the background:
- Google Drive -> `gog api call drive v3 about.get --params '{"fields":"storageQuota"}' -j`, Gmail and Photos holding `usage` past `usageInDrive`
- Drive folders and files -> `gog drive du --depth 2 --max 0 -j`, `gog drive inventory --sort size --order desc --max 50 -j`
- Drive for desktop -> `DriveFS/<id>/content_cache` takes the walk, `DriveFS/canceled_uploads/<id>/cancel_upload_data.txt` names original paths
- MEGA -> `mega-df` for account, rubbish bin, and versions, `mega-du -h --versions <path>`, `mega-find / --type=f --size=+<threshold> -l`
- B2 and S3 -> `rclone size --b2-versions --json <remote>:` for B2 versions, `rclone backend list-multipart-uploads <remote>:` for S3
- Google Drive orphans -> `rclone backend rescue <remote>:` lists orphaned files that hold quota
- Google Drive trash -> `rclone size --drive-trashed-only <remote>:`
- `rclone` remotes -> `rclone about <remote>: --json` for quota and trash, which bucket remotes lack

Every later read of an `rclone` remote takes one saved listing:

```bash
rclone lsjson -R --files-only --hash --no-mimetype --no-modtime "${remote}:${path}" > "${listing}"
LISTING=${listing} FLOOR=${floor} TOP=${top} duckdb <<'SQL'
SET VARIABLE floor = getenv('FLOOR')::BIGINT;
SET VARIABLE top = getenv('TOP')::INTEGER;
CREATE TABLE files AS FROM read_json(getenv('LISTING'));
FROM files SELECT listed: sum(Size);
FROM (FROM files SELECT parts: string_split(Path, '/'), Size), range(1, len(parts)) AS levels(depth)
SELECT folder: array_to_string(parts[:depth], '/'), bytes: sum(Size) GROUP BY ALL HAVING bytes >= $floor ORDER BY ALL;
FROM files SELECT Size, copies: count(), redundant: (count() - 1) * Size, paths: list(Path ORDER BY Path)
WHERE Size > 0 AND Hashes IS NOT NULL GROUP BY Hashes, Size HAVING copies > 1 ORDER BY redundant DESC LIMIT $top;
SQL
```

Hidden bytes are `used` minus `listed` minus `trashed`, which is version history on OneDrive and SharePoint. A version read over the `top` largest files explains them, each list opening with the current version, and bytes it leaves unexplained are the `gap` fact:

```bash
eval "${ rclone config dump | jq -r --arg r "${remote}" '.[$r] | @sh "token=\(.token | fromjson | .access_token) drive=\(.drive_id)"';}"
Versions.read() {
    xh -b GET "https://graph.microsoft.com/v1.0/drives/${drive}/items/${2%%$'\t'*}/versions" "Authorization:Bearer ${token}" |
        jq -c --arg path "${2#*$'\t'}" '{$path, versions: (.value | length), old: add(.value[1:][].size)}'
}
mapfile -t -C Versions.read -c 1 items < <(
    jq -r --argjson n "${top}" 'sort_by(-.Size)[:$n][] | [(.ID | split("#") | last), .Path] | @tsv' "${listing}")
```

## [02]-[JUDGMENT]

Duplicate groups and version rows decide each clean:
- Folder holding only copies of files elsewhere, renamed members included -> one folder purge
- Copies under unrelated names (a deed and a title policy) -> a misfile row for the owner, deleting none
- Many copies of one template -> stay
- Versions concentrated under one folder -> a cleanup scoped to that folder, keeping history elsewhere
- Version growth -> a `ruling` row for the library's version limit and for working files kept off the drive

## [03]-[CLEAN]

OneDrive cleans need `Files.ReadWrite.All` among the `access_scopes` that `rclone config show <remote>` prints. Remotes without it sign in again first:

```bash
rclone config update "${remote}" access_scopes "Files.ReadWrite.All Sites.ReadWrite.All offline_access"
rclone config reconnect "${remote}:"
```

Each store takes its own call:
- Drive trash -> `gog api call drive v3 files.emptyTrash --allow-write --force`
- MEGA trash -> `mega-rm -r -f '//bin/*'`
- OneDrive recycle bin -> signed-in Chrome, as it keeps each deleted copy and no `rclone` call empties it
- Cloud versions -> `rclone cleanup --dry-run <remote>:<folder>` on the folder the version read names, as a root run drops every earlier revision
- MEGA versions -> `mega-deleteversions -f <path>`
- Cloud duplicates -> `rclone purge <remote>:<folder>` per copy folder, `rclone deletefile <remote>:<path>` per other copy
- Drive canceled uploads -> deletion only where `gog drive search` matches each by name and size, as one can be the only copy
- Local copies of iCloud Drive files -> Foundation's `evictUbiquitousItemAtURL` through the call below, printing `true` per evicted file
- Other File Provider downloads -> Finder's `Remove Download`, as deleting a File Provider file deletes it in the cloud
- Unsynced or uncertain local files -> stay, with cloud drives kept on demand
- Quota after a clean -> `rclone about <remote>: --json`, `trashed` growing where removed bytes wait in the recycle bin before `used` falls

```bash
osascript -l JavaScript -e 'function run(argv) { ObjC.import("Foundation"); return argv.map(p => $.NSFileManager.defaultManager.evictUbiquitousItemAtURLError($.NSURL.fileURLWithPath(p), null)).join(" ") }' "${paths[@]}"
```
