# [ARCHITECTURE]

Library tiers, names, and folders under `libs/`.

## [01]-[LIBRARIES]

Libraries solve one problem of their field once, in general form, for every product that can read them:
- Libraries state capability and take policy as caller data, naming no product
- Host operations take typed host objects, and addressing a host from another process is a concept of its own
- Logic a second product needs moves into a library before a copy exists

## [02]-[TIERS]

Libraries sit in one tier, and imports point down the table alone:

| [INDEX] | [TIER] | [FOLDER]                                        | [HOLDS]                                     |
| :-----: | :----- | :---------------------------------------------- | :------------------------------------------ |
|  [01]   | Agent  | `ai/<category>/<package>`                       | Agent protocols, harness mods, agent tools  |
|  [02]   | Host   | `<vendor>/<category>/<package>`, C++ `<vendor>` | Facts and code of one vendor's applications |
|  [03]   | OS     | `<os>/<package>`                                | Bindings implementing field contracts       |
|  [04]   | Field  | `<field>/<package>`                             | Capability of a field, naming no vendor     |

## [03]-[NAMES]

Names take a bare field term only when their unit holds that field whole, in general form:
- Units holding one kind of N take that kind's qualifier
- Names state the concept a unit holds, never its mechanism, plugin format, or runtime
- Names a host, wire format, or tool resolves stay exact

## [04]-[FOLDERS]

Categories name a field outliving their members, and packages hold one concept of it:
- Category folders hold categories or packages, never both
- Packages holding more than one concept keep code in concept folders, under a root `PLACEMENT.txt` outside C++
- `placeholder/` folders mark where siblings join a category outside C++, holding `PLACEMENT.txt` alone
- Empty template folders keep `.gitkeep` outside C++
- C++ packages hold one folder per concept their SDK or field names, with its C face and units, and no template folder, `PLACEMENT.txt`, or `.gitkeep`

## [05]-[HOST_LIBRARIES]

Vendors hold `applications/<application>` packages beside `platform/<package>` packages:
- Application packages import platform and field packages, never one another
- Logic more than one application needs joins a platform package, and logic any reader can use joins a field library
- Products own their plugins, and libraries own no plugin identity, panel, or tool

Application packages outside C++ share one folder template, and a concept one host alone states takes its own folder:

| [INDEX] | [FOLDER]       | [HOLDS]                                                                  |
| :-----: | :------------- | :----------------------------------------------------------------------- |
|  [01]   | `scripting/`   | Application service, object access, declarations, undo, script envelopes |
|  [02]   | `events/`      | Host events as streams                                                   |
|  [03]   | `document/`    | Document model and its records                                           |
|  [04]   | `text/`        | Text and fonts mapped onto `graphics/typography`                         |
|  [05]   | `export/`      | Renders and file output                                                  |
|  [06]   | `workspace/`   | Panels, menus, tools, canvas input, shortcut sets                        |
|  [07]   | `preferences/` | Preference files and preference objects                                  |
|  [08]   | `requests/`    | Records another process sends, keyed by specifier                        |

## [06]-[RUNTIMES]

Packages compiling more than one TypeScript program mark each file's runtime by suffix, and application package code without one runs inside its application:
- `.node.ts` runs on Node, `.es5.ts` in ExtendScript or Acrobat JavaScript
- `.shared.ts` runs in every runtime of its package, its program reading no runtime's types
- Each runtime takes one TypeScript program selecting its files by suffix
- UXP code reads a value only Node computes through a `with { type: 'macro' }` import of a `.node.ts` export, and `@rasm/uxp/vite` runs that export at build and inlines its return value
- `uxp` names the UXP platform package alone

## [07]-[PLACEMENT]

Each declaration goes to the first owner that states its subject:
- Fact of one application -> its application package
- Fact every application of a vendor shares -> that vendor's platform package
- Behavior naming no vendor -> field library
- Build of a target format -> its build tool's package, or the vendor platform package whose code it needs
- Agent tool, resource, or instruction -> `ai/` package or product
- Value of one product -> that product, passed as caller data

## [08]-[TYPESCRIPT]

Packages sit at these paths:

```text
libs/typescript/
├── ai/
│   ├── protocol/
│   │   ├── mcp/                  @rasm/mcp
│   │   ├── report/               @rasm/agent-report
│   │   └── placeholder/
│   ├── harness/
│   │   ├── claude-code/          @rasm/claude-code
│   │   ├── policy/               @rasm/agent-policy
│   │   └── placeholder/
│   └── tools/
│       ├── applications/         @rasm/application-tools
│       ├── typography/           @rasm/typography-tools
│       └── placeholder/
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
│       ├── object-model/         @rasm/object-model
│       ├── uxp/                  @rasm/uxp
│       └── placeholder/
├── macos/
│   ├── automation/               @rasm/macos-automation
│   ├── launchd/                  @rasm/launchd
│   └── darwin/                   @rasm/darwin
├── system/
│   ├── process/                  @rasm/process
│   └── shell/                    @rasm/shell
├── network/
│   ├── rpc/                      @rasm/rpc
│   └── ssh/                      @rasm/ssh
├── observability/
│   └── telemetry/                @rasm/telemetry
├── data/
│   ├── database/                 @rasm/database
│   ├── object-storage/           @rasm/object-storage
│   ├── search/                   @rasm/search
│   ├── format/                   @rasm/format
│   └── placeholder/
├── graphics/
│   ├── harfbuzz/                 @rasm/harfbuzz
│   ├── icons/                    @rasm/icons
│   ├── typography/               @rasm/typography
│   └── placeholder/
├── developer/
│   ├── nx/                       @rasm/nx
│   └── vite/                     @rasm/vite
├── messaging/
│   └── webhooks/                 @rasm/webhooks
└── web/
    ├── hosting/                  @rasm/web-hosting
    ├── react-controls/           @rasm/react-controls
    ├── media/                    @rasm/media
    └── placeholder/
```

## [09]-[SWIFT]

Modules sit at these paths:

```text
libs/swift/
├── data/
│   └── Encoding/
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
└── macos/
    ├── SPI/
    ├── Launchd/
    ├── Privacy/
    ├── AppleEvents/
    ├── Automation/
    └── AutomationServer/
```

Use `docs/typescript/Workspace.md` for manifests, entries, and imports.

## [10]-[CPP]

Packages sit at these paths, a vendor's package being its vendor folder, as one SDK states every concept it holds:

```text
libs/cpp/
└── rhino/                        rasm-rhino, one folder per Rhino SDK concept
```

Use `docs/cpp/Workspace.md` for the CMake tree, presets, and native bindings.
