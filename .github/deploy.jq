# --- [OPERATIONS] -----------------------------------------------------------------------

def affected:
    test("(?:\\A|\u0000)(?:"
        + "(?:infra|libs/typescript/(?:data/errors|system/process|web/hosting)|products/developer/nx/pulumi)/"
        + "|(?:flake[.](?:nix|lock)|nx[.]json|tsconfig[.]base[.]json|package[.]json|pnpm-(?:workspace|lock)[.]yaml"
        + "|[.]config/xcode/sparkle[.]xcconfig|[.]github/(?:workflows/deploy[.]yml|deploy[.]jq))(?=\n?(?:\u0000|\\z)))");

def converged($sha):
    map(.operation) == ["up", "preview"]
    and (.[0].stack as $stack | all(.[]; .revision == $sha and .result == "succeeded" and .stack == $stack));

def updates:
    select(length > 0)
    | "### Pulumi operations", "",
      (.[] | ([.resourceChanges | objects | to_entries[] | "\(.value) \(.key)"] | join(", ")) as $changes
        | "- \(.stack) · \(.revision[:12]) · \(.operation) · \(.result): \($changes)");
