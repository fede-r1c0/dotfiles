#!/usr/bin/env bats
# Tests for terragrunt-cache-clean.sh

setup() {
    SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_DIRNAME")" && pwd)"
    SCRIPT="$SCRIPT_DIR/terragrunt-cache-clean.sh"

    TEST_DIR="$(mktemp -d)"
    cd "$TEST_DIR"

    # Isolate the shared plugin cache from the real one on this machine
    export TF_PLUGIN_CACHE_DIR="$TEST_DIR/fake-plugin-cache"
}

teardown() {
    cd /
    rm -rf "$TEST_DIR"
}

# Build a representative Terragrunt tree:
#   prod/vpc/.terraform/                          (cache dir)
#   prod/vpc/.terragrunt-cache/a/b/.terraform/    (cache dir nested in a cache dir)
#   prod/vpc/.terragrunt-cache/a/b/.terraform.lock.hcl  (lockfile inside a cache)
#   prod/vpc/.terraform.lock.hcl                  (lockfile)
#   prod/rds/.terraform/                          (cache dir)
#   prod/rds/.terraform.lock.hcl                  (lockfile)
#   dev/vpc/main.tf                               (must survive)
create_fixture() {
    mkdir -p prod/vpc/.terraform/providers
    mkdir -p prod/vpc/.terragrunt-cache/a/b/.terraform/providers
    mkdir -p prod/rds/.terraform
    mkdir -p dev/vpc

    touch prod/vpc/.terraform.lock.hcl
    touch prod/rds/.terraform.lock.hcl
    touch prod/vpc/.terragrunt-cache/a/b/.terraform.lock.hcl
    touch dev/vpc/main.tf
    touch prod/vpc/main.tf
}

# ==============================================================================
# Help and Version Tests
# ==============================================================================

@test "shows help with -h flag" {
    run "$SCRIPT" -h
    [ "$status" -eq 0 ]
    [[ "$output" == *"USAGE"* ]]
}

@test "shows help with --help flag" {
    run "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"terragrunt-cache-clean"* ]]
}

@test "shows version with -v flag" {
    run "$SCRIPT" -v
    [ "$status" -eq 0 ]
    [[ "$output" == *"version"* ]]
}

@test "rejects unknown options" {
    run "$SCRIPT" --bogus
    [ "$status" -eq 1 ]
    [[ "$output" == *"Unknown option"* ]]
}

@test "rejects a second positional argument" {
    run "$SCRIPT" . extra
    [ "$status" -eq 1 ]
    [[ "$output" == *"Unexpected argument"* ]]
}

# ==============================================================================
# Path Resolution Tests
# ==============================================================================

@test "fails on a nonexistent path" {
    run "$SCRIPT" "$TEST_DIR/nope"
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not exist"* ]]
}

@test "accepts a file argument and scans its parent directory" {
    create_fixture
    run "$SCRIPT" prod/vpc/main.tf --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"prod/vpc"* ]]
}

@test "exits 0 when there is nothing to clean" {
    mkdir -p empty
    run "$SCRIPT" empty
    [ "$status" -eq 0 ]
    [[ "$output" == *"Nothing to clean"* ]]
}

# ==============================================================================
# Discovery Tests
# ==============================================================================

@test "finds .terragrunt-cache directories" {
    create_fixture
    run "$SCRIPT" . --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *".terragrunt-cache"* ]]
}

@test "finds .terraform directories" {
    create_fixture
    run "$SCRIPT" . --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *".terraform"* ]]
}

@test "prunes nested caches so they are not counted twice" {
    create_fixture
    run "$SCRIPT" . --dry-run
    [ "$status" -eq 0 ]
    # 3 cache dirs, not 4: the .terraform inside .terragrunt-cache is pruned
    [[ "$output" == *"3 directory(ies)"* ]]
}

@test "ignores lockfiles nested inside a cache directory" {
    create_fixture
    run "$SCRIPT" . --dry-run
    [ "$status" -eq 0 ]
    # 2 lockfiles, not 3: the one inside .terragrunt-cache is pruned
    [[ "$output" == *"2 lockfile(s)"* ]]
}

@test "--keep-lockfile skips lockfiles entirely" {
    create_fixture
    run "$SCRIPT" . --dry-run --keep-lockfile
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 lockfile(s)"* ]]
}

# ==============================================================================
# Dry Run Tests
# ==============================================================================

@test "dry run removes nothing" {
    create_fixture
    run "$SCRIPT" . --dry-run
    [ "$status" -eq 0 ]
    [ -d prod/vpc/.terraform ]
    [ -d prod/vpc/.terragrunt-cache ]
    [ -f prod/vpc/.terraform.lock.hcl ]
}

@test "dry run reports dry run mode" {
    create_fixture
    run "$SCRIPT" . -n
    [ "$status" -eq 0 ]
    [[ "$output" == *"Dry run"* ]]
}

# ==============================================================================
# Removal Tests
# ==============================================================================

@test "removes cache directories and lockfiles with --yes" {
    create_fixture
    run "$SCRIPT" . --yes
    [ "$status" -eq 0 ]
    [ ! -d prod/vpc/.terraform ]
    [ ! -d prod/vpc/.terragrunt-cache ]
    [ ! -d prod/rds/.terraform ]
    [ ! -f prod/vpc/.terraform.lock.hcl ]
    [ ! -f prod/rds/.terraform.lock.hcl ]
}

@test "preserves non-cache files" {
    create_fixture
    run "$SCRIPT" . --yes
    [ "$status" -eq 0 ]
    [ -f dev/vpc/main.tf ]
    [ -f prod/vpc/main.tf ]
}

@test "--keep-lockfile preserves lockfiles while removing caches" {
    create_fixture
    run "$SCRIPT" . --yes --keep-lockfile
    [ "$status" -eq 0 ]
    [ ! -d prod/vpc/.terraform ]
    [ -f prod/vpc/.terraform.lock.hcl ]
    [ -f prod/rds/.terraform.lock.hcl ]
}

@test "is idempotent when re-run" {
    create_fixture
    run "$SCRIPT" . --yes
    [ "$status" -eq 0 ]
    run "$SCRIPT" . --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"Nothing to clean"* ]]
}

# ==============================================================================
# Confirmation Tests
# ==============================================================================

@test "cancelling the prompt exits 2 and removes nothing" {
    create_fixture
    run bash -c "echo n | '$SCRIPT' ."
    [ "$status" -eq 2 ]
    [ -d prod/vpc/.terraform ]
    [ -f prod/vpc/.terraform.lock.hcl ]
}

@test "confirming the prompt removes the caches" {
    create_fixture
    run bash -c "echo y | '$SCRIPT' ."
    [ "$status" -eq 0 ]
    [ ! -d prod/vpc/.terraform ]
}

# ==============================================================================
# Plugin Cache Tests
# ==============================================================================

@test "leaves TF_PLUGIN_CACHE_DIR alone by default" {
    create_fixture
    mkdir -p "$TF_PLUGIN_CACHE_DIR/registry"
    run "$SCRIPT" . --yes
    [ "$status" -eq 0 ]
    [ -d "$TF_PLUGIN_CACHE_DIR" ]
}

@test "--plugin-cache lists the shared cache in a dry run" {
    create_fixture
    mkdir -p "$TF_PLUGIN_CACHE_DIR/registry"
    run "$SCRIPT" . --dry-run --plugin-cache
    [ "$status" -eq 0 ]
    [[ "$output" == *"fake-plugin-cache"* ]]
}

@test "--plugin-cache removes the shared cache" {
    create_fixture
    mkdir -p "$TF_PLUGIN_CACHE_DIR/registry"
    run "$SCRIPT" . --yes --plugin-cache
    [ "$status" -eq 0 ]
    [ ! -d "$TF_PLUGIN_CACHE_DIR" ]
}

@test "--plugin-cache warns about the machine-wide impact" {
    create_fixture
    mkdir -p "$TF_PLUGIN_CACHE_DIR/registry"
    run "$SCRIPT" . --yes --plugin-cache
    [ "$status" -eq 0 ]
    [[ "$output" == *"every project on this machine"* ]]
}

@test "--plugin-cache removes the shared cache even when it sits under the scan target" {
    # Regression: living inside TARGET is not the same as being queued for
    # removal — the scan only matches cache-named directories.
    create_fixture
    mkdir -p "$TF_PLUGIN_CACHE_DIR/registry"
    run "$SCRIPT" "$TEST_DIR" --yes --plugin-cache
    [ "$status" -eq 0 ]
    [ ! -d "$TF_PLUGIN_CACHE_DIR" ]
}

@test "--plugin-cache tolerates a missing plugin cache directory" {
    create_fixture
    export TF_PLUGIN_CACHE_DIR="$TEST_DIR/absent"
    run "$SCRIPT" . --dry-run --plugin-cache
    [ "$status" -eq 0 ]
    [[ "$output" == *"3 directory(ies)"* ]]
}

# ==============================================================================
# Failure Handling Tests
# ==============================================================================

@test "an unremovable path does not abort the rest of the queue" {
    mkdir -p a_locked/.terraform z_ok/.terraform
    touch z_ok/.terraform.lock.hcl
    chmod 500 a_locked

    run "$SCRIPT" . --yes
    chmod 700 a_locked

    # Everything after the failure still got cleaned
    [ ! -d z_ok/.terraform ]
    [ ! -f z_ok/.terraform.lock.hcl ]
}

@test "removal failures are reported and exit 4" {
    mkdir -p a_locked/.terraform z_ok/.terraform
    chmod 500 a_locked

    run "$SCRIPT" . --yes
    chmod 700 a_locked

    [ "$status" -eq 4 ]
    [[ "$output" == *"could not remove"* ]]
    [[ "$output" == *"could not be removed"* ]]
}

@test "an unreadable plugin cache does not abort the local cleanup" {
    mkdir -p proj/.terraform
    mkdir -p "$TF_PLUGIN_CACHE_DIR"
    chmod 000 "$TF_PLUGIN_CACHE_DIR"

    run "$SCRIPT" . --yes --plugin-cache
    chmod 700 "$TF_PLUGIN_CACHE_DIR"

    [ "$status" -eq 0 ]
    [ ! -d proj/.terraform ]
    [[ "$output" == *"not accessible"* ]]
}

@test "reports bytes actually freed, not the pre-scan estimate" {
    mkdir -p ok/.terraform locked/.terraform
    dd if=/dev/zero of=ok/.terraform/blob bs=1k count=2048 2>/dev/null
    dd if=/dev/zero of=locked/.terraform/blob bs=1k count=5120 2>/dev/null
    chmod 500 locked

    run "$SCRIPT" . --yes
    chmod 700 locked

    [[ "$output" == *"7.0MB to free"* ]]
    [[ "$output" == *"Freed 2.0MB"* ]]
}

# ==============================================================================
# Working Directory Safety Tests
# ==============================================================================

@test "running inside a cache directory does not delete it" {
    mkdir -p proj/.terraform/providers
    cd proj/.terraform

    run "$SCRIPT" --yes

    [ "$status" -eq 0 ]
    [ -d "$TEST_DIR/proj/.terraform" ]
}

@test "running inside a cache directory explains why nothing was removed" {
    mkdir -p proj/.terragrunt-cache
    cd proj/.terragrunt-cache

    run "$SCRIPT" --yes

    [[ "$output" == *"not removed itself"* ]]
    [[ "$output" == *"parent directory"* ]]
}

# ==============================================================================
# Symlink Tests
# ==============================================================================

@test "a symlinked cache directory is removed" {
    mkdir -p real_store/plugins proj
    ln -s "$TEST_DIR/real_store" proj/.terraform

    run "$SCRIPT" . --yes

    [ "$status" -eq 0 ]
    [ ! -L proj/.terraform ]
}

@test "removing a symlinked cache never follows into the target" {
    mkdir -p real_store/plugins proj
    ln -s "$TEST_DIR/real_store" proj/.terraform

    run "$SCRIPT" . --yes

    # Shared storage behind the link must survive
    [ -d real_store/plugins ]
}

# ==============================================================================
# Quiet Mode Tests (output contract)
# ==============================================================================

@test "quiet mode prints nothing on a successful run" {
    mkdir -p proj/.terraform

    run "$SCRIPT" . --yes --quiet

    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -d proj/.terraform ]
}

@test "quiet dry run still prints the plan" {
    mkdir -p proj/.terraform

    run "$SCRIPT" . --dry-run --quiet

    [ "$status" -eq 0 ]
    [[ "$output" == *"proj/.terraform"* ]]
}

# ==============================================================================
# Provider Selection Tests
# ==============================================================================

# Populate a fake plugin cache:
#   hashicorp/aws        5.100.0, 6.58.0
#   hashicorp/vault      4.4.0
#   alekc/kubectl        2.1.3
create_provider_cache() {
    local base="$TF_PLUGIN_CACHE_DIR/registry.terraform.io"
    mkdir -p "$base/hashicorp/aws/5.100.0/darwin_arm64"
    mkdir -p "$base/hashicorp/aws/6.58.0/darwin_arm64"
    mkdir -p "$base/hashicorp/vault/4.4.0/darwin_arm64"
    mkdir -p "$base/alekc/kubectl/2.1.3/darwin_arm64"
}

provider_versions() {
    find "$TF_PLUGIN_CACHE_DIR" -mindepth 4 -maxdepth 4 -type d 2>/dev/null | sort
}

@test "--list reports cached providers" {
    create_provider_cache
    run "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"hashicorp/aws"* ]]
    [[ "$output" == *"6.58.0"* ]]
    [[ "$output" == *"4 cached provider build(s)"* ]]
}

@test "--list strips the default registry prefix" {
    create_provider_cache
    run "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" != *"registry.terraform.io/hashicorp"* ]]
}

@test "--list removes nothing" {
    create_provider_cache
    run "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [ "$(provider_versions | wc -l)" -eq 4 ]
}

@test "--list tolerates an empty plugin cache" {
    mkdir -p "$TF_PLUGIN_CACHE_DIR"
    run "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"empty"* ]]
}

@test "--provider removes every version of one provider" {
    create_provider_cache
    run "$SCRIPT" --provider hashicorp/aws --yes
    [ "$status" -eq 0 ]
    [ ! -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/hashicorp/aws/5.100.0" ]
    [ ! -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/hashicorp/aws/6.58.0" ]
}

@test "--provider leaves other providers untouched" {
    create_provider_cache
    run "$SCRIPT" --provider hashicorp/aws --yes
    [ "$status" -eq 0 ]
    [ -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/hashicorp/vault/4.4.0" ]
    [ -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/alekc/kubectl/2.1.3" ]
}

@test "--provider with @version removes only that version" {
    create_provider_cache
    run "$SCRIPT" --provider hashicorp/aws@5.100.0 --yes
    [ "$status" -eq 0 ]
    [ ! -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/hashicorp/aws/5.100.0" ]
    [ -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/hashicorp/aws/6.58.0" ]
}

@test "--provider accepts a fully qualified registry path" {
    create_provider_cache
    run "$SCRIPT" --provider registry.terraform.io/alekc/kubectl --yes
    [ "$status" -eq 0 ]
    [ ! -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/alekc/kubectl/2.1.3" ]
}

@test "--provider supports glob patterns" {
    create_provider_cache
    run "$SCRIPT" --provider 'hashicorp/*' --yes
    [ "$status" -eq 0 ]
    [ ! -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/hashicorp/aws/6.58.0" ]
    [ ! -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/hashicorp/vault/4.4.0" ]
    [ -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/alekc/kubectl/2.1.3" ]
}

@test "--provider dry run removes nothing" {
    create_provider_cache
    run "$SCRIPT" --provider hashicorp/aws --dry-run
    [ "$status" -eq 0 ]
    [ "$(provider_versions | wc -l)" -eq 4 ]
}

@test "--provider counts provider versions, not directories" {
    create_provider_cache
    run "$SCRIPT" --provider hashicorp/aws --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"2 provider version(s)"* ]]
}

@test "--provider fails when nothing matches" {
    create_provider_cache
    run "$SCRIPT" --provider nope/nope --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"No cached provider matches"* ]]
}

@test "--provider rejects path traversal patterns" {
    create_provider_cache
    run "$SCRIPT" --provider '../../../etc' --yes
    [ "$status" -eq 1 ]
    [ -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/hashicorp/aws/6.58.0" ]
}

@test "--provider requires a value" {
    run "$SCRIPT" --provider
    [ "$status" -eq 1 ]
    [[ "$output" == *"requires a value"* ]]
}

@test "--provider and --plugin-cache are mutually exclusive" {
    create_provider_cache
    run "$SCRIPT" --provider hashicorp/aws --plugin-cache --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"mutually exclusive"* ]]
    [ -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/hashicorp/aws/6.58.0" ]
}

@test "--provider rejects a PATH argument" {
    create_provider_cache
    run "$SCRIPT" "$TEST_DIR" --provider hashicorp/aws --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"drop the PATH argument"* ]]
}

@test "--provider honours the confirmation prompt" {
    create_provider_cache
    run bash -c "echo n | '$SCRIPT' --provider hashicorp/aws"
    [ "$status" -eq 2 ]
    [ -d "$TF_PLUGIN_CACHE_DIR/registry.terraform.io/hashicorp/aws/6.58.0" ]
}

# ==============================================================================
# Quiet Mode Tests
# ==============================================================================

@test "quiet mode suppresses per-path removal output" {
    create_fixture
    run "$SCRIPT" . --yes --quiet
    [ "$status" -eq 0 ]
    [[ "$output" != *"removed:"* ]]
    [ ! -d prod/vpc/.terraform ]
}
