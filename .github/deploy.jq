# --- [CONSTANTS] ------------------------------------------------------------------------

def deploy_path:
    test("^(infra/|libs/typescript/(data/errors|system/process|web/hosting)/|products/developer/nx/pulumi/|flake[.](nix|lock)$|nx[.]json$|tsconfig[.]base[.]json$|package[.]json$|pnpm-(workspace|lock)[.]yaml$|[.]config/xcode/sparkle[.]xcconfig$|[.]github/(workflows/deploy[.]yml|deploy[.]jq)$)");

# --- [OPERATIONS] -----------------------------------------------------------------------

def affected:
    split("\u0000") | any(.[]; deploy_path);

def updates:
    select(length > 0)
    | "### Pulumi operations", "",
      (.[] | "- \(.stack) · \(.revision[:12]) · \(.operation) · \(.result): \([.resourceChanges | objects | to_entries[] | "\(.value) \(.key)"] | join(", "))");
