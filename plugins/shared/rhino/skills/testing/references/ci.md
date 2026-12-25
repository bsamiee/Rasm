# [CI]

Rhino tests need a runner that allows both a Rhino install and a license.

## [01]-[RUNNERS]

| [INDEX] | [RUNNER]                    | [INSTALL]                   | [LICENSE]       | [STATUS]                                       |
| :-----: | :-------------------------- | :-------------------------- | :-------------- | :--------------------------------------------- |
|  [01]   | GitHub-hosted Windows       | Silent installer            | `RHINO_TOKEN`   | Core-hour billing while Rhino runs             |
|  [02]   | Self-hosted macOS           | Machine owner               | Signed-in Rhino | Template host, runner in the signed-in session |
|  [03]   | Self-hosted Windows desktop | Machine owner               | Signed-in Rhino | Rhino processes and plug-in files persist      |
|  [04]   | Linux container             | `rhino3d` apt package       | `RHINO_TOKEN`   | Hosted suites in `Headless`, no view or skin   |
|  [05]   | GitHub-hosted macOS         | `setup-rhino3d@v4` dmg copy | None            | No license route for an ephemeral Mac          |
|  [06]   | GitHub-hosted Linux         | None                        | None            | Rhino-free projects                            |

- Self-hosted macOS runners run as a LaunchAgent (`svc.sh install`) of the user signed in to Rhino, as Rhino needs a user session
- Rhino-free projects run on every runner in a separate job

## [02]-[LICENSING]

- `RHINO_TOKEN` holds a core-hour billing token from a team with no licenses in it, read by Rhino from the test process environment
- Windows Server and Linux license through that token alone, with Rhino 9 enabled on the billing team, and macOS takes no token
- Missing or invalid tokens throw `Rhino.Runtime.NotLicensedException` or `PAL_SEHException` on the first native call
- Linux keeps its license cache under `$HOME/.config/McNeel`, and containers run as a user with a writable `HOME`
- Test steps alone take the token, as a secret
- Windows desktops also take a key through the installer (`LICENSE_METHOD=STANDALONE LICENSE_KEY=<key>`), which binds to one machine for good

## [03]-[INSTALL]

`mcneel/setup-rhino3d@v4` installs Rhino on Windows and macOS runners:
- `email-address` is the address McNeel's download form takes
- `major-version` and `release-version` (`latest`, `rc`) choose a channel, and a WIP build installs through `download-url`
- `download-url` overrides both and installs one build, its file name holding `rhino_<major>.`
- Windows installs to `C:\Program Files\Rhino <major>`, and macOS copies the `.app` to `/Applications`

Download URLs resolve by channel slug, and their redirect names a versioned file that serves as cache key:

```bash
curl -fsS -o /dev/null -w '%{redirect_url}' --get --data-urlencode 'slug=rhino-for-<windows|mac>/9/latest' --data-urlencode "email=${EMAIL}" https://www.rhino3d.com/www-api/download/direct
```

- Slugs end in `latest`, `latest/rc`, or `wip` after the major
- Pinned Windows builds install with no slug from `https://files.mcneel.com/dujour/exe/<yyyymmdd>/rhino_<build>.exe`
- Take the build from the RhinoCommon version the tests restore, and convert its third field from `yyddd` to `yyyymmdd` for the directory
- Choose the Mac app independently of the Windows SDK installer. Match the SDK major and meet the minimum build in `RhinoSdkLine`
- Compare build dates before calling the releases one nightly. The final version field alone cannot establish a shared date

Linux installs from McNeel's apt repository:

```bash
wget -qO- https://mcneel-packages.s3.amazonaws.com/mcneel-packages.gpg.key | gpg --dearmor -o /usr/share/keyrings/mcneel-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/mcneel-archive-keyring.gpg] https://mcneel-packages.s3.amazonaws.com/deb stable main" > /etc/apt/sources.list.d/mcneel.list
apt-get update && apt-get install -y "rhino3d=<version>" && apt-mark hold rhino3d
```

- `stable main` resolves to the newest nightly build, so images pin `rhino3d=<version>` and hold it
- Rhino.Inside finds Rhino at `/usr/lib/rhino3d`
- Rhino on Linux includes no .NET runtime, so images install `aspnetcore-runtime-10.0`, which `rhino-compute` runs on too

## [04]-[SEQUENCE]

1. Checkout without persisted credentials
2. .NET SDK install, `global.json` selecting Microsoft.Testing.Platform for `dotnet test`
3. NuGet cache keyed on lock files
4. Install the pinned Windows build or use the signed-in macOS installation
5. Verify the installed build and core path before starting the host
6. Test project build in `Headless` or `Interface`, by suite
7. `dotnet test --configuration <mode> --no-build --results-directory <absolute-dir>` with `RHINO_TOKEN` on the Windows Server step
8. Upload the results folder and Rhino's installer log with `if: ${{ !cancelled() }}`
9. `dorny/test-reporter` with `reporter: dotnet-trx` writes a check run and the job summary from TRX files
10. Package and publish in a separate job with `needs` on the test job

Job settings:
- `concurrency` with `cancel-in-progress` per pull request stops billing for superseded runs
- `queue: max` keeps every push to the default branch
- `timeout-minutes` above the hang dump timeout, so a hang ends in a dump before the job is killed
- `permissions: contents: read` at workflow level, `checks: write` on the job that reports
- `fail-fast: false` across runners keeps each platform's results

## [05]-[FAILURES]

| [INDEX] | [SYMPTOM]                                   | [CAUSE]                                             |
| :-----: | :------------------------------------------ | :-------------------------------------------------- |
|  [01]   | `ResolveRhinoApplication` launch error      | Rhino or its .NET runtime absent at launch          |
|  [02]   | `NotLicensedException`, `PAL_SEHException`  | `RHINO_TOKEN` absent from the test step             |
|  [03]   | Job killed at timeout without dumps         | Job timeout below hang dump timeout                 |
|  [04]   | Locked `.rhp` or `.gha` on self-hosted runs | Rhino process left from an earlier run              |
|  [05]   | Linux tests break after an image rebuild    | Unpinned `rhino3d` package moved to a newer nightly |
|  [06]   | Host refuses a Rhino older than RhinoCommon | Installed Rhino predates the RhinoCommon package    |
