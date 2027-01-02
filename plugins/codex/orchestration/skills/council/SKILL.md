---
name: council
description: Trigger this if the user says 'council'.
---

# [DELEGATE_COUNCIL]

Before an audit, address outstanding PR comments and fix known issues. Give council the updated implementation; do not defer known fixes until reviews return. If the user wants to discard the implementation and explore new ideas, skip fixes to code being replaced.

Bring in one delegate per provider (Anthropic, OpenAI, Google) to help with the user's request, usually for review or feedback. Use one strong model from each, at high reasoning effort. If the user's instructions name council members, use those. Otherwise the members are Claude Fable, GPT Sol, and Gemini Neon.

For GPT Sol, use the newest listed Sol version unless the user supplied a model ID. Choose it from the native subagent catalog for a local delegate or resolve `<model>` for the CLI with this command. Report an unavailable family if the lookup fails.

```bash
codex debug models | jq -er '[.models[] | select(.visibility == "list") | .slug | select(test("^gpt-[0-9]+([.][0-9]+)*-sol$"))] | max_by([scan("[0-9]+") | tonumber]) // error("No listed GPT Sol model")'
```

Your own provider's delegate is a fresh subagent. Reach the remaining delegates through their own harness as background commands run from the checkout, with the brief written to a file. Commands follow provider order Anthropic, OpenAI, Google:

```bash
claude -p "$(cat <brief>)" --model fable --effort high --permission-mode plan
timeout 90m codex exec --sandbox read-only -m <model> -c model_reasoning_effort='"xhigh"' -o <answer> "$(cat <brief>)" </dev/null
agy -p "$(cat <brief>)" --disable-slash-commands --model gemini-4-neon-xhigh --output-format json --print-timeout 90m \
    --settings '{"permissions":{"deny":["write_file(*)"]}}'
```

`agy` prints JSON: the answer is `.response`, and an empty one or a `.finished_reason` is a failed delegate whatever the exit code. If you cannot reach every provider, or a named member is unavailable, report it instead of substituting.

Give each delegate the request and relevant context. For review or feedback, keep their work read-only. Tell each delegate to start no delegates of its own. Collect their responses and summarize the useful findings, disagreements, and recommended next steps.

Do not wait idle. When a result arrives, decide what to fix at once while the other delegates run. Do not edit files while a delegate still reviews the same checkout. If the user's instructions mark a delegate as non-blocking, do not wait for it; treat a late result as feedback and do not record its score.

For a code review, ask each delegate for a score out of 10. Count each review pass as one round. A fresh review after fixes starts a new round. Round one reads the whole change. Later rounds read the new diff and open findings only. Have each delegate grade every finding `blocker`, `should`, or `nit` with its evidence, and keep one ledger of finding, grade, and outcome so a settled finding is not raised again.

If the work ends in a pull request, put the results in the PR description. Put this section before the model and harness line at the end:

```markdown
## Council review

Rounds: 2

| Delegate | Round 1 | Round 2 |
| --- | --- | --- |
| Claude Fable | 7/10 | 9/10 |
| GPT Sol | 8/10 | 10/10 |
| Gemini Neon | 7/10 | 9/10 |
```

If a delegate gives no score, write `no score`. Do not invent one. If the PR is open, edit the description. Do not post a comment for this. If there is no PR, put the same results in the final reply only.

If you agree with their recommendations, make the changes and request a fresh review while a `blocker` or `should` stays open. Run three rounds at most, or five while a blocker in security, data loss, or concurrency stays open with evidence. Nits alone start no round. Give the user both sides, in two lines each, of any finding disputed after two replies or open at the last round. Reaching the last round is not approval.

Do not let repeated reviews result in scope creep. It is your job to fight to keep scope limited. If fixes grow the diff past the change under review, end the council and rethink the approach.
