# [OXLINT_FIXTURES]

Each run of the `oxlint-plugin-taraz` benchmark reads the same 18 TypeScript files. This series keeps 17 inputs from the fixtures at `176c6e988c` and updates the containment sample from that commit's library. Earlier runs used different inputs. Start a new series when replacing a sample and record its digest below.

Paths follow `libs/typescript/`. All files use the repository's MIT license.

| [INDEX] | [FIXTURE]                                            | [SHA_256]                                                          |
| :-----: | :--------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `adobe/applications/acrobat/suppress-dialogs.es5.ts` | `c813429431f1c31b049b38e0ff410e8683bf266acc18687a79b5af9b7d3cdba1` |
|  [02]   | `adobe/platform/extendscript/host.es5.ts`            | `c4bd2be8d1c1922ab1674b1c367073025a52e5c777d06a93196b51661fdc2447` |
|  [03]   | `adobe/platform/object-model/containment.ts`         | `bda4d55a7e94ae9069ff005d06ac12425a265b80a434a5a532c35d8f7b82d0b9` |
|  [04]   | `ai/mcp/server.ts`                                   | `293dd2acd6f9908b6866dd503df5c79a45307e7fe620296b1793696dacf62216` |
|  [05]   | `data/database/schema/table.ts`                      | `ecc7c5ab5a097925285bb8c4de978536fb2c5cac0729fa0afdbca76752d68a7a` |
|  [06]   | `data/search/query.ts`                               | `73e9b1dcbb72724c1682e232ef5200b3263dac448d984a372c55a74f33b34134` |
|  [07]   | `developer/nx/executor.ts`                           | `eea2e002aa864de7cff669888cdcec9b99ec65562843cb9d25d9c22e0357a6cc` |
|  [08]   | `documents/pdf/content/text.ts`                      | `4fcb0ee7eb0bd481bdb0de0f753cea01b41437254ca9c525c9d3a444b30ea1fe` |
|  [09]   | `graphics/color/theme/palette.ts`                    | `3b13f5423edc8eb39a33b9c665f971ed14ef6f15209faa99156bb54f7984331b` |
|  [10]   | `graphics/vector/path.ts`                            | `9977f4cf61a42ae79eeb37de882b2c8d4c60f15c9111df18a3e96fb4f01cf3bb` |
|  [11]   | `macos/darwin/processes.ts`                          | `cd78fce1e8cdfa88b4cc054241c67ce0f981610c01f539f35085a245f512ebb4` |
|  [12]   | `messaging/webhooks/receiver.ts`                     | `37b39f7d97e2c07bf35f36228a162cd1c189990589b7ffb6adbd0eaf0b5937d6` |
|  [13]   | `network/ssh/protocol/mux.ts`                        | `02c3359d7c18c738ebaa9979899f33e0e7fdad0095fbbd90d4409b9ab9f4190a` |
|  [14]   | `observability/telemetry/sdk/node.ts`                | `d877bd40175a4d1e06c09fd8083248c7e2928150baa3bf4dfc3b483ff1eb05ae` |
|  [15]   | `system/shell/evaluation/expansion.ts`               | `0bec766c48dd88667f2f9995470e4a642dd0b9f202a77539a41ffefce86b354a` |
|  [16]   | `typography/typesetting/composition/paragraph.ts`    | `893db5f1ec4276fb256154dd936db2873746518e292690b0f1b805132fbcccd0` |
|  [17]   | `web/ui/collection/focus-strip.ts`                   | `aade0f646065f91676e6df53bae25cb1a9808924d7100836db3130b4ea4d072b` |
|  [18]   | `web/ui/overlay/host.ts`                             | `25e959bb1f7753a046f43e298dc9ff82ed46f38fbbfe2b139af75ba4b10df51d` |
