# Scripts 01. The bash in the scripts, and `lib/common.sh`

Every script in `scripts/` is built from the same small set of bash constructs and the same helper functions. This
guide explains them **once**, so `02-the-scripts.md` can talk about what each script does instead of how bash works.

## The problem

A lifecycle script runs for 20 minutes against a real AWS account. It must stop at the first error (never continue
half-done), ask before anything expensive, be safe to start again after a failure, print what it does, and never
print a secret. Six scripts need the same tools for that, so the tools live in one file.

## The pieces

| File                    | Role                                                                                                  |
| ----------------------- | ----------------------------------------------------------------------------------------------------- |
| `scripts/lib/common.sh` | strict mode, paths, output, checks, `confirm`, tfvars readers, Terraform helpers, the CI tfvars check |
| `scripts/*.sh`          | each starts with `source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"`                              |

## The picture

```mermaid
flowchart LR
    C["lib/common.sh<br/>set -euo pipefail · REPO_ROOT · TF_DIR<br/>log info warn fail · elapsed<br/>require_* · confirm<br/>tfvar tfvar_raw · tf tf_apply<br/>cost_guardian_installed · check_ci_tfvars_copy"]
    C --> A[apply-all.sh]
    C --> T[teardown.sh]
    C --> S[smoke-test.sh]
    C --> G1[github-setup.sh]
    C --> G2[github-ci-secrets.sh]
    C --> CG[cost-guardian.sh]
```

## Part 1: the bash you need

### The first lines of every script

```bash
#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
```

- **`#!/usr/bin/env bash`** (the shebang): run this file with the `bash` found in `PATH`. The file also needs the
  executable bit (`chmod +x`): a zip or a Windows copy can lose it (`git diff --summary` shows `mode change`).
- **`source file`** runs the file **in the current shell**: its functions and variables stay available. Running it
  (`bash file`) would start a new shell, and everything it defined would be gone.
- **`"${BASH_SOURCE[0]}"`** is the path of the current script file, so the library is found from any folder
  (`./scripts/apply-all.sh`, `scripts/apply-all.sh`, `cd scripts && ./apply-all.sh`). `$0` would break when sourced.

### Strict mode

```bash
set -euo pipefail
```

| Flag          | Means                                | Without it                                                     |
| ------------- | ------------------------------------ | -------------------------------------------------------------- |
| `-e`          | stop at the first command that fails | a failed `terraform init` and the script goes on to `apply`    |
| `-u`          | an unset variable is an error        | a typo `$regoin` silently becomes an empty string              |
| `-o pipefail` | `a \| b` fails if `a` fails          | `terraform plan \| tee log` would "succeed" with a broken plan |

**Where `-e` does NOT stop**, on purpose: inside an `if` condition, on the left of `&&` / `||`, after `!`. So:

```bash
if kubectl get crd applicationsets.argoproj.io > /dev/null 2>&1; then …   # a "no" is not an error
value=$(kubectl get --raw … 2> /dev/null || true)                          # a failed lookup is an empty value
```

**Reading an exit code without stopping:**

```bash
set +e                                       # allow failure for one command
terraform plan -detailed-exitcode -out=tfplan
code=$?                                      # 0 = no changes, 1 = error, 2 = changes
set -e
```

### Output and streams

| Construct                                         | Means                                                                                           |
| ------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `printf '%s\n' "$x"`                              | print exactly `$x` (`echo` interprets some strings, `printf` never does)                        |
| `>&2`                                             | to **stderr**: warnings and errors, so they show even when stdout is redirected                 |
| `> /dev/null`, `2> /dev/null`, `> /dev/null 2>&1` | throw away stdout, stderr, both                                                                 |
| `cmd \| tail -n 40`                               | only the last 40 lines; **stderr does not go through a pipe**: `2>&1 \| tail` to see errors too |

### Variables and expansions

| Construct                    | Means                                                           | Example in the scripts                         |
| ---------------------------- | --------------------------------------------------------------- | ---------------------------------------------- |
| `"$var"`                     | always in double quotes: a value with spaces stays one argument | everywhere                                     |
| `$(cmd)`                     | command substitution: the command's output as a value           | `region=$(tfvar … region)`                     |
| `${var:-default}`            | `default` if `var` is unset or empty                            | `${code:-none}`, `"${1:-}"` with `-u`          |
| `$(( a - b ))`               | integer arithmetic                                              | `$(( ${eip_quota%.*} - eip_used + eip_ours ))` |
| `${var%.*}`                  | cut the shortest `.…` from the end                              | `5.0` → `5` (AWS quotas are decimals)          |
| `"$@"`, `"${@:2}"`           | every argument; every argument from the 2nd                     | `tf infra plan` → `terraform -chdir=… plan`    |
| `local x`                    | a variable only inside the function                             | `confirm`, `tf_apply`                          |
| `arr=(a b c)`, `"${arr[@]}"` | an array, and all its elements                                  | `REPO_SECRETS=(…)`, `results+=("PASS …")`      |
| `SECONDS`                    | bash counts the seconds since the start by itself               | `elapsed`                                      |

### Tests and conditions

| Construct                                   | Means                                                                                                       |
| ------------------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| `[ -f file ]`, `[ -n "$x" ]`, `[ -z "$x" ]` | file exists; string not empty; string empty                                                                 |
| `[ "$a" = "$b" ]`, `[ "$n" -gt 0 ]`         | string equal; number greater                                                                                |
| `[[ "$x" =~ ^regex$ ]]`                     | regex match (bash only): input validation, `confirm`                                                        |
| `[[ " $list " == *" $x "* ]]`               | is `$x` a word of the space-separated `$list` (`KEEP_NAMESPACES`)                                           |
| `cmd && a \|\| b`                           | **not** an if-else: `b` also runs when `a` fails (shellcheck SC2015); use `if`, except when `b` is harmless |
| `case "$1" in a) … ;; *) … ;; esac`         | choose by the argument (`--skip-karpenter`, `plan \| apply \| test \| destroy`)                             |

### Loops: the "wait for the result" pattern

```bash
for _ in $(seq 1 40); do                          # up to 40 × 15 s = 10 minutes
  [ -z "$(lbc_load_balancers)$(lbc_security_groups)" ] && break
  sleep 15
done
```

The single most important pattern of the scripts. A controller works **asynchronously**: `kubectl delete` returns, and
the load balancer, its security groups or the EBS volume disappear seconds or minutes later. So the script asks
again and again **whether the result is there**, with a limit, then checks once more and reports. `_` is the
conventional name of a loop variable that is not used.

### Input, heredocs, cleanup

| Construct                               | Means                                                                                                          |
| --------------------------------------- | -------------------------------------------------------------------------------------------------------------- |
| `read -r -p "Question " answer`         | read one line; `-r` keeps backslashes                                                                          |
| `cmd <<< "$var"`                        | a variable as the command's stdin (a "here-string"): `jq … <<< "$json"`                                        |
| `cmd < file`                            | a file as stdin: `gh secret set INFRA_TFVARS < terraform.tfvars` (the value never appears in the command line) |
| `cat > f << EOF … EOF`                  | a heredoc: multi-line text, `$vars` expanded (`backend.hcl`)                                                   |
| `<< 'EOF'`                              | quoted: nothing expanded (the teardown override, the smoke test's YAML uses `EOF2` with expansion)             |
| `trap cleanup EXIT`                     | run `cleanup` when the script ends, also after an error or Ctrl+C                                              |
| `shopt -s nullglob`                     | a glob without a match becomes empty, not the literal pattern                                                  |
| `while IFS= read -r -d '' f; do … done` | read NUL-separated names (`find -print0`): safe with any file name                                             |

### The small tools

| Tool                                                | Used for                                                                 |
| --------------------------------------------------- | ------------------------------------------------------------------------ |
| `jq -r '.a.b'`, `jq -e`, `jq -n --arg x "$x" '{…}'` | read JSON; exit code by the result; build JSON safely (no string gluing) |
| `sed -nE 's/…(x)…/\1/p'`                            | print only the matching lines, replaced by the captured part             |
| `grep -qF "text" file`                              | quiet, fixed-string search: only the exit code matters                   |
| `command -v tool`                                   | is the tool installed (exit code)                                        |
| `curl -fsS`                                         | fail on HTTP errors, silent, but show errors                             |

## Part 2: `lib/common.sh`, function by function

### Paths

```bash
set -euo pipefail
REPO_ROOT=$(git rev-parse --show-toplevel)
TF_DIR="$REPO_ROOT/terraform"
SCRIPT_DIR="$REPO_ROOT/scripts"
export REPO_ROOT TF_DIR SCRIPT_DIR
```

- Loading the library **turns on strict mode** in the calling script too (`source` runs in the same shell).
- **`git rev-parse --show-toplevel`**: the repository root, wherever you start the script from. Every path is built
  from it: no script depends on the current folder.
- `export`: child processes (one script calling another, e.g. `apply-all.sh` → `github-ci-secrets.sh`) see them too.

### Output

```bash
log()  { printf '\n==> %s\n' "$*"; }        # a step:            ==> Checks
info() { printf '    %s\n' "$*"; }          # a detail, indented
warn() { printf 'WARNING: %s\n' "$*" >&2; } # to stderr, the script goes on
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }   # to stderr, the script STOPS

SECONDS=0
elapsed() { printf '%dm%02ds' $((SECONDS / 60)) $((SECONDS % 60)); }   # 17m57s
```

- **`"$*"`** joins every argument into one string: `log "Teardown of" "$project"` works.
- **The difference between `warn` and `fail`** is the decision the script makes: a missing cost guardian is a
  `warn`, a wrong IP is a `fail` (the apply would fail 20 minutes later anyway).

### Checks

```bash
require_tools() {
  local tool
  for tool in "$@"; do
    command -v "$tool" > /dev/null || fail "$tool is not installed"
  done
}
require_aws() { aws sts get-caller-identity > /dev/null 2>&1 || fail "the AWS CLI is not logged in (…)"; }
require_gh()  { gh auth status > /dev/null 2>&1 || fail "gh is not logged in: run gh auth login"; }
```

**Fail early:** everything that would break in the middle of a long run is checked in the first seconds.

### `confirm`: Enter means no

```bash
confirm() {
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}
```

- The function's exit code is the regex match: 0 (true) only for `y`, `Y`, `yes`, `YES`…
- **`[y/N]`**: the capital N is the default; a plain Enter is **no**. A tired Enter never applies anything.
- Use: `confirm "Apply this plan?" || fail "stopped"`. (Live test 1: the `[y/N]` stopped a "lost" `apply-all.sh` that
  ran hours later in the wrong shell.)

### Reading tfvars without parsing HCL

```bash
# region = "eu-west-1"  ->  eu-west-1
tfvar() {
  sed -nE "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" "$1" | head -n 1
}
# enable_karpenter = true  ->  true
tfvar_raw() {
  sed -nE "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*([^#[:space:]]+).*/\1/p" "$1" | head -n 1
}
```

- **`tfvar`** reads a one-line, quoted **string** (`project_name`, `region`, `owner`); **`tfvar_raw`** an unquoted value
  (`true`, `3`), up to a space or a `#` comment.
- `-n` + `/p`: print only the matching line, replaced by the captured group `\1`. `head -n 1`: the first match.
- **Lists and objects are never parsed:** that would need real HCL parsing. The whole file goes to CI as one secret.

### Terraform helpers

```bash
tf() { terraform -chdir="$TF_DIR/$1" "${@:2}"; }   # tf infra output -raw cluster_name

tf_apply() {
  local root=$1 code
  log "terraform plan: $root"
  set +e
  tf "$root" plan -input=false -detailed-exitcode -out=tfplan
  code=$?
  set -e
  case $code in
    0) info "$root: no changes"; rm -f "$TF_DIR/$root/tfplan"; return 0 ;;
    2) ;;                                            # changes: go on
    *) fail "terraform plan failed in $root" ;;
  esac
  confirm "Apply this plan to $root?" || fail "stopped by you: nothing was applied in $root"
  tf "$root" apply -input=false tfplan
  rm -f "$TF_DIR/$root/tfplan"
}
```

- **`-chdir`** runs Terraform in a root without `cd` (the script's own folder never changes).
- **Plan to a file → show → ask → apply exactly that file:** what you approved is what is applied, no `-auto-approve`.
  The plan file can contain secrets: it is deleted right after (and git-ignored).
- **No changes → no question:** a re-run after a failure goes quickly through the finished roots.

### Two checks against drift

```bash
cost_guardian_installed() {
  jq -e '(.resources // []) | length > 0' "$TF_DIR/account/terraform.tfstate" > /dev/null 2>&1
}
```

- The cost guardian's **local** state has resources → it was installed from this machine. `jq -e` sets the exit code by
  the result; `// []` handles a missing field; `2> /dev/null` hides a missing file. No AWS call, so it can be wrong
  (installed from another machine), which is why the scripts only print a message based on it.

```bash
INFRA_TFVARS_FILE="$TF_DIR/infra/terraform.tfvars"
tfvars_hash()  { sha256sum "$INFRA_TFVARS_FILE" | cut -d ' ' -f 1; }
gh_variable()  { gh variable list --json name,value --jq ".[] | select(.name == \"$1\") | .value"; }

check_ci_tfvars_copy() {
  # … gh missing or CI not connected: nothing to compare
  if [ "$(gh_variable INFRA_TFVARS_SHA256)" = "$(tfvars_hash)" ]; then
    info "the CI copy of terraform/infra/terraform.tfvars is up to date"
  else
    warn "the CI copy of terraform/infra/terraform.tfvars is OUTDATED: CI plans with the old values."
  fi
}
```

- CI uses a **copy** of the tfvars (a secret). A secret can never be read back, but a hash can be compared: the
  upload stores the file's SHA-256 next to it, and `apply-all.sh` compares. Updating the copy stays a deliberate step.

## Check it

```bash
bash -n scripts/*.sh scripts/lib/common.sh                 # syntax only, runs nothing
(cd scripts && shellcheck -x ./*.sh lib/*.sh)             # -x: follow the `source` of common.sh
bash -c 'source scripts/lib/common.sh; tfvar terraform/infra/terraform.tfvars region'
bash -c 'source scripts/lib/common.sh; confirm "Test?" && echo yes || echo no'
```

## When it fails

| Symptom                                       | Meaning                                                                  |
| --------------------------------------------- | ------------------------------------------------------------------------ |
| `permission denied` running a script          | the executable bit was lost: `chmod +x scripts/*.sh`                     |
| `fatal: not a git repository`                 | started outside the repository (`git rev-parse` needs it)                |
| `unbound variable`                            | `set -u` found a typo or a missing argument: `${1:-}` for optional ones  |
| a filtered command prints nothing             | an empty `grep` is not "nothing happened": run it unfiltered with `2>&1` |
| shellcheck SC2317 locally, SC2329 in the code | an older shellcheck (apt 0.9): the same check renamed                    |

## More

- `02-the-scripts.md`: what each script does with these tools.
- `docs/notes.md`: "Lifecycle scripts" (the decisions, the bash table), "Live test 1" (the terminal lessons).
