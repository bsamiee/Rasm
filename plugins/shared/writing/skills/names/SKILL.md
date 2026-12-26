---
name: names
description: "Use when naming or renaming a repository, product, app, package, command, or folder, covering identity and structural names"
---

# [WRITING_NAMES]

Identity names belong to things people install, launch, search for, or cite independently. Structural names tell readers where a part belongs and what it does inside a larger work.

## [01]-[IDENTITY]

Identity names pass each test:
- True: meaning is the subject, its defining act, or an object related to it in a way one sentence states
- Specific: meaning fits no neighboring product, and holds after scope grows, code is rewritten, or an upstream is renamed
- Sayable: 1 to 3 syllables and at most 9 letters, spelled after one hearing
- Typed: one lowercase ASCII word serves each id the product has (package, import, command, URL), capitalized in prose alone
- Clean: dictionary lookup confirms meaning, with no vulgar, religious, or political sense in another major language

Daily commands can take a short form of 2 to 4 letters (`rg`).

Sources, strongest first:
- Word for the subject in another language (`youki`, `Kysely`, `Knip`), from a language of the owner, of the field, or in rare use
- Object from the subject's field, or from a craft with matching structure (`Zellij`, `Hanko`)
- Plain concrete noun, or a joined pair (`Garage`, `Iceberg`, `Ladybird`)
- Real word changed by one visible step (`Traefik`, `Vitess`), where its unchanged form passes True and fails Specific or Sayable
- Acronym with an expansion that states the subject (`witr`)
- Related products share a source where words relate as products do (`Sunshine` host, `Moonlight` client), otherwise form alone

Forms that fail:
- Fits any product: `nexus`, `hub`, `studio`, `core`, `engine`, `bridge`, `works`, `labs`
- Description: `<verb>-<noun>`, `<field>-tool`, `<adjective><noun>`
- Formula affix: `open-`, `super-`, `turbo-`, `tiny-`, `-ify`, `-ly`, `-kit`, `-craft`, `-flow`, `-ai`
- Borrowed identity: another product, vendor, language, or version inside a name
- Borrowed theme: stock theme of a field (nautical for containers), or a language picked for sound over meaning
- Unanchored: invented syllables, mascot, private reference

Each row names one subject with a failing and a passing name:

| [INDEX] | [SUBJECT]                       | [FAILS]                      | [PASSES]                | [REASON]                               |
| :-----: | :------------------------------ | :--------------------------- | :---------------------- | :------------------------------------- |
|  [01]   | Query builder                   | `open-querykit`              | `Kysely`                | Finnish word for query, no affix       |
|  [02]   | Tracer of a process's cause     | `ProcessInsight`             | `witr`                  | Acronym of "why is this running"       |
|  [03]   | Stream host and its client      | `StreamCore`, `StreamClient` | `Sunshine`, `Moonlight` | Client reflects what host emits        |
|  [04]   | Request router                  | `Rahdar`                     | `Hashti`                | Road keeper also means highwayman      |
|  [05]   | Storage service                 | `Anba`                       | `Anbar`                 | Clipped form holds no meaning          |
|  [06]   | Layout built from few shapes    | `LayoutKit`                  | `Girih`                 | Five tile shapes compose every pattern |
|  [07]   | Message bus under every service | `DataFlow`                   | `Qanat`                 | Buried channel feeds all above it      |
|  [08]   | Platform base                   | `Substrate`                  | `Oinarri`, `Darsena`    | Basque foundation, and a harbor basin  |

## [02]-[STRUCTURE]

Folders, categories, modules, and packages inside a product take plain terms their field and spec use:
- Packages with a registry id are `<product>` then field terms broad to narrow, in ecosystem case and separator (`<product>-<language>-parser`)
- Closing words name a role consumers recognize (`cli`, `client`, `worker`). Labels such as `impl`, `types`, and `misc` leave the subject unnamed
- Mechanism words (`runtime`) close a name only where the field uses them as that part's term
- One word names one concept across languages, and one axis orders one directory level
- Children omit their parent's word, except a folder spelled as its registry id (`crates/<product>-cli`)
- Parts take an identity name once used alone outside their parent (`wry`), elsewhere identity words appear as a registry id prefix alone

Each row names one place with a failing and a passing name:

| [INDEX] | [FAILS]                     | [PASSES]                  | [REASON]                              |
| :-----: | :-------------------------- | :------------------------ | :------------------------------------ |
|  [01]   | `parsers/parser-json`       | `parsers/json`            | Child repeats parent                  |
|  [02]   | `<product>-runtime`         | `<product>-worker`        | Consumers add a worker, not a runtime |
|  [03]   | `apps/web`, `apps/partners` | `apps/web`, `apps/mobile` | Form and audience on one level        |
|  [04]   | `<product>/workshop`        | `<product>/build`         | Figurative word inside structure      |

## [03]-[CHOOSING_AN_IDENTITY]

For a new public identity, establish what distinguishes the subject from its neighbors. Look up candidate meanings and check availability where the name will be published. Explain the connection and any relevant collision for each viable choice. Recommend the strongest fit when the choice is open. Use an identity the user supplied directly.

## [04]-[RENAMES]

Read the named operation or folder with the declarations and readers that give it meaning. Use the field's noun for a value or concept and its verb for an operation. When a name joins unrelated responsibilities, separate them at their owners. When several names describe one concept, unify the declaration and its uses.

Use language tooling for symbol renames. Follow imports, exports, generated bindings, registrations, paths, configuration, and docs. Preserve spellings external systems resolve unless their contract changes too. Remove obsolete paths and names as their readers move. Retain a redirect only when the public compatibility contract requires it.
