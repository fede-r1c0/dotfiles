# terragrunt-cache-clean.sh

Clean the local Terragrunt/Terraform caches that make `terragrunt init` reuse stale state.

## Features

- **Terragrunt-aware**: removes `.terragrunt-cache/`, not only `.terraform/`
- **Plugin cache support**: optionally wipes the shared `$TF_PLUGIN_CACHE_DIR`
- **Per-provider targeting**: purge one provider (or one version) instead of the whole cache
- **Inventory**: `--list` shows what is cached and how much each build weighs
- **Dry run**: preview every path and the space it frees before deleting
- **Confirmation prompt**: destructive by nature, so it asks first (`--yes` to skip)
- **Nested-cache safe**: prunes the descent, so caches inside caches are never counted twice
- **Lockfile control**: `--keep-lockfile` preserves `.terraform.lock.hcl`

## What it removes

| Path | Contents |
|------|----------|
| `.terragrunt-cache/` | Terragrunt module/unit working copies |
| `.terraform/` | Terraform init state + downloaded provider plugins |
| `.terraform.lock.hcl` | Provider lockfile (regenerated on next init) |
| `$TF_PLUGIN_CACHE_DIR` | Shared provider plugin cache — only with `--plugin-cache` |

## Quick Usage

```bash
# Clean the current directory tree (asks for confirmation)
tgclean

# Preview without deleting (safe)
tgclean --dry-run
tgclean -n

# Clean a specific directory
tgclean infra/prod

# Clean the directory containing a file
tgclean infra/prod/main.tf

# Keep the provider lockfiles
tgclean --keep-lockfile

# Inspect the shared provider cache
tgclean --list

# Drop one provider (all versions), keep everything else
tgclean --provider hashicorp/aws

# Drop a single version
tgclean --provider hashicorp/aws@6.58.0

# Also wipe the shared plugin cache, no prompt
tgclean --plugin-cache --yes
```

## Options

| Short | Long | Description |
|-------|------|-------------|
| `-n` | `--dry-run` | Preview without deleting |
| `-p` | `--plugin-cache` | Also wipe the shared `$TF_PLUGIN_CACHE_DIR` |
| `-L` | `--list` | List cached providers by size, remove nothing |
| `-P` | `--provider` | Remove one provider from the shared cache |
| `-l` | `--keep-lockfile` | Keep `.terraform.lock.hcl` files |
| `-y` | `--yes` | Skip the confirmation prompt |
| `-q` | `--quiet` | Suppress non-essential output |
| `-h` | `--help` | Show help |
| `-v` | `--version` | Show version |

## The shared plugin cache

`zsh/.zsh/iac.zsh` exports:

```bash
export TF_PLUGIN_CACHE_DIR="$HOME/.terraform.d/plugin-cache"
```

Every project on this machine shares that directory, and it grows without bound —
it is normal for it to reach several GB. It is **not** touched unless you pass
`--plugin-cache`, because wiping it forces every project to re-download its
providers on the next init.

Reach for `--plugin-cache` when a provider binary is corrupt or architecture-mismatched
(the classic `Incompatible provider version` on `darwin_arm64`). For everything else,
the per-directory clean is enough.

## Targeting a single provider

Wiping the whole cache to fix one provider is almost always overkill: a handful of
`hashicorp/aws` versions can account for most of its size. Inspect it first:

```console
$ tgclean --list

      SIZE  PROVIDER                     VERSION    PLATFORM
   784.1MB  hashicorp/aws                6.58.0     darwin_arm64
   776.2MB  hashicorp/aws                6.57.1     darwin_arm64
   769.9MB  hashicorp/aws                6.56.0     darwin_arm64
    63.0MB  hashicorp/helm               3.1.0      darwin_arm64
    54.1MB  alekc/kubectl                2.1.3      darwin_arm64

ℹ 4.1GB across 13 cached provider build(s)
```

Then remove only what you need:

| Pattern | Matches |
|---------|---------|
| `hashicorp/aws` | every cached version of that provider |
| `hashicorp/aws@6.58.0` | that one version |
| `registry.terraform.io/hashicorp/aws` | same as above — the registry prefix is optional |
| `'hashicorp/*'` | every provider in the namespace (quote it so the shell does not expand it) |

The cache layout is `<registry>/<namespace>/<type>/<version>/<platform>/`, and
`--provider` matches against that inventory rather than building paths from your
input, so a pattern can never resolve outside the cache directory. Removal is also
refused for any path that would fall outside it.

`--provider` and `--plugin-cache` are mutually exclusive, and `--provider` operates
on the shared cache only, so it takes no `PATH` argument.

## When to use

- `Incompatible provider version` errors on `darwin_arm64`
- A provider is no longer used but keeps getting installed (e.g. `hashicorp/template`)
- After changing `versions.tf` or `required_providers`
- `init` failing with inconsistent state

## Exit Codes

| Code | Meaning |
|------|---------|
| 0 | Success (or nothing to clean) |
| 1 | Error (invalid path, invalid options, etc.) |
| 2 | User cancelled operation |
| 4 | Finished, but some paths could not be removed (permissions) |

## Behaviour notes

- **Partial failures don't stop the run.** A path that cannot be removed is
  reported and skipped; everything else is still cleaned, and the script exits 4.
- **`Freed` reports what was actually removed**, which can be less than the
  `to free` estimate printed before the deletion.
- **Symlinked caches are removed as links.** The target is never followed, so a
  `.terraform` pointing at shared storage is unlinked without touching the store.
- **The scan root is never removed.** Running from inside a `.terraform/` or
  `.terragrunt-cache/` directory warns and cleans only what is below it, so it
  cannot delete your working directory.
- **`--quiet` is silent on success**, for cron use. `--dry-run --quiet` still
  prints the plan, since that is the point of a dry run.
