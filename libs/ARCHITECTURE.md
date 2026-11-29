# [ARCHITECTURE]

Library tiers, names, folders, and growth slots under `libs/`, every language alike.

## [01]-[LIBRARIES]

Libraries solve one problem of their field once, in general form, for every product that can read them:
- Libraries state capability and take policy (paths, rule tables, names, URLs, runtimes, transports) as caller data
- Libraries name no product and no agent harness, and their files, members, and descriptions word the field's concept
- Host operations take typed host objects and return records, and addressing a host from another process is a concept of its own
- Products keep logic no other product needs, and logic a second product needs moves into a library before a copy exists

## [02]-[TIERS]

Libraries sit in one tier, and imports point down the table alone:

| [INDEX] | [TIER] | [FOLDER]                        | [HOLDS]                                            |
| :-----: | :----- | :------------------------------ | :------------------------------------------------- |
|  [01]   | Agent  | `ai/<category>/<package>`       | Agent protocols, harness mods, agent tools, output |
|  [02]   | Host   | `<vendor>/<category>/<package>` | Facts and code of one vendor's applications        |
|  [03]   | Field  | `<field>/<package>`             | Capability of a field, naming no vendor            |

Host and field libraries import no `ai/` package and no `effect/ai` module, and field libraries import no host library.

## [03]-[NAMES]

Names take a bare field term only when their unit holds that field's concept whole, in general form:
- Units holding one kind of N take that kind's qualifier: vendor, platform, tool, runtime, script, or format
- Units pass when no sibling of another kind could sit beside them and claim the same name
- Package names are global under `@rasm` and take their category as qualifier where another category can claim the word
- Swift `package` declarations share one namespace across every module, so the test runs across modules
- Folders and files name the concept they hold, never a mechanism (`rpcs`, `operations`, `host`), a plugin format, or a runtime
- Names a host, wire format, or tool resolves stay exact

## [04]-[FOLDERS]

Categories name a field outliving their members, and packages hold one concept of it:
- Category folders hold categories or packages, never both
- Package roots hold manifests, program configuration, and `PLACEMENT.txt`, and code sits in concept folders
- `PLACEMENT.txt` states in at most 5 lines what joins the folder and what takes a new one
- Growth slots are `placeholder/` folders holding `.gitkeep` and `PLACEMENT.txt`, one in each category expecting more members
- Template folders a package holds no code for yet keep `.gitkeep`

## [05]-[HOST_LIBRARIES]

Vendors hold `applications/<application>` packages beside `platform/<package>` packages:
- Application packages import platform and field packages, never another application package
- Platform packages import no application package
- Logic more than one application needs joins a platform package
- Logic a reader outside the vendor can use joins a field library each application package adapts
- Typesetting shows the rule: shaping, justification, and kashida sit in `graphics/typography`, and each application maps its own members onto its style type
- Each application ships one plugin per product, and plugin identity, panels, and tools belong to that product

Application packages share one folder template, and a concept one host alone states takes a folder in that host's package:

| [INDEX] | [FOLDER]       | [HOLDS]                                                                                   |
| :-----: | :------------- | :---------------------------------------------------------------------------------------- |
|  [01]   | `scripting/`   | Application service, object access, specifiers, guarded reads and writes, undo, envelopes |
|  [02]   | `events/`      | Host events and notifications as streams                                                  |
|  [03]   | `document/`    | Document model and its records                                                            |
|  [04]   | `text/`        | Text, fonts, style mapping onto `graphics/typography`, kerning, runs                      |
|  [05]   | `export/`      | Renders and file output                                                                   |
|  [06]   | `workspace/`   | Panels, menus, tools, tool options, canvas input, shortcut sets                           |
|  [07]   | `preferences/` | Preference files and preference objects                                                   |
|  [08]   | `requests/`    | Records another process sends, keyed by specifier, with their handlers                    |

## [06]-[RUNTIMES]

Application package code runs inside its application unless its file suffix names another runtime:
- `.node.ts` runs outside the application on Node
- `.es5.ts` runs in the ExtendScript or Acrobat JavaScript engine
- Each runtime takes one TypeScript program selecting its files by suffix, as `*.workers.test.ts` selects the workerd program
- `uxp` names the UXP platform package alone: manifests, plugin runtime, Spectrum controls, builds, packaging, and installs

## [07]-[PLACEMENT]

Each new declaration goes to the first owner that states its subject:
- Fact or behavior of one application -> `<vendor>/applications/<application>/<concept>`
- Fact or behavior every application of a vendor shares -> `<vendor>/platform/<package>`
- Behavior whose definition names no vendor -> field library
- Tool schema, tool description, MCP resource, or agent instruction -> `ai/` package or product
- Name, path, URL, port, or rule table of one product -> product, passed as caller data

## [08]-[TYPESCRIPT]

Packages sit at these paths, and each `placeholder/` marks a slot for the next member:

```text
libs/typescript/
├── ai/
│   ├── protocol/
│   │   ├── mcp/                  @rasm/mcp
│   │   └── placeholder/
│   ├── harness/
│   │   ├── claude-code/          @rasm/claude-code
│   │   ├── policy/               @rasm/agent-policy
│   │   └── placeholder/
│   ├── tools/
│   │   ├── applications/         @rasm/application-tools
│   │   ├── typography/           @rasm/typography-tools
│   │   └── placeholder/
│   └── output/
│       └── report/               @rasm/agent-report
├── automation/
│   ├── object-model/             @rasm/object-model
│   └── placeholder/              platform-neutral interface contract, once a second platform server exists
├── creative-cloud/
│   ├── applications/
│   │   ├── acrobat/              @rasm/acrobat
│   │   ├── aftereffects/         @rasm/aftereffects
│   │   ├── illustrator/          @rasm/illustrator
│   │   ├── indesign/             @rasm/indesign
│   │   ├── mediaencoder/         @rasm/mediaencoder
│   │   ├── photoshop/            @rasm/photoshop
│   │   ├── premierepro/          @rasm/premierepro
│   │   └── placeholder/
│   └── platform/
│       ├── installation/         @rasm/creative-cloud-installation
│       ├── extendscript/         @rasm/extendscript
│       ├── uxp/                  @rasm/uxp
│       └── placeholder/
├── macos/
│   ├── automation/               @rasm/macos-automation
│   ├── runtime/                  @rasm/macos-runtime
│   └── darwin/                   @rasm/darwin
├── linux/placeholder/
├── windows/placeholder/
├── system/
│   ├── process/                  @rasm/process
│   ├── shell/                    @rasm/shell
│   └── placeholder/
├── network/
│   ├── rpc/                      @rasm/rpc
│   └── ssh/                      @rasm/ssh
├── observability/
│   └── telemetry/                @rasm/telemetry
├── data/
│   ├── database/                 @rasm/database
│   ├── object-storage/           @rasm/object-storage
│   └── placeholder/
├── text/
│   ├── matching/                 @rasm/matching
│   ├── numbering/                @rasm/numbering
│   ├── format/                   @rasm/format
│   └── placeholder/
├── graphics/
│   ├── icons/                    @rasm/icons
│   ├── typography/               @rasm/typography
│   └── placeholder/
├── corpora/
│   ├── quran/                    @rasm/quran
│   └── placeholder/
├── developer/
│   ├── nx/                       @rasm/nx
│   ├── vite/                     @rasm/vite
│   └── placeholder/
├── messaging/
│   └── webhooks/                 @rasm/webhooks
└── web/
    ├── hosting/                  @rasm/web-hosting
    ├── react-controls/           @rasm/react-controls
    ├── media/                    @rasm/media
    └── placeholder/
```

## [09]-[SWIFT]

Modules sit at these paths, and each `placeholder/` marks a slot for the next member:

```text
libs/swift/
├── data/
│   ├── Encoding/
│   └── Errors/
├── network/
│   ├── RPC/
│   └── placeholder/
├── system/
│   ├── Concurrency/
│   ├── Diagnostics/
│   ├── Files/
│   ├── Host/
│   └── Processes/
├── observability/
│   └── Telemetry/
├── distribution/
│   └── Updater/
├── macos/
│   ├── SPI/
│   ├── Runtime/
│   ├── Privacy/
│   ├── AppleEvents/
│   ├── Automation/
│   └── AutomationServer/
└── creative-cloud/placeholder/
```

Use `docs/typescript/Workspace.md` for manifests, entries, and imports.
