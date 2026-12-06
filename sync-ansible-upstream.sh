#!/bin/bash
# Sync this deployment with the upstream template in src/datalab-ansible-terraform.
#
# Usage:
#   ./sync-ansible-upstream.sh
#
# The script first offers to check out upstream's latest release in the submodule (skipped
# when SYNC_SKIP_RELEASE_CHECK is set, as dlmeta does), then updates itself from upstream,
# asks which of its own changes to stage (without committing them), and continues as the new
# version. After syncing and committing, it lists the tracked files that the upstream template
# does not have (or has only for its own use, see UPSTREAM_ONLY), and asks whether to remove
# each one. Files that belong to the deployment are never listed (see is_deployment_file).
# These removals are staged but not committed.
set -e -u -o pipefail

if [ $# -gt 0 ]; then
    echo "Usage: $0" >&2
    exit 1
fi

# Check for DATALAB_ANSIBLE_TEMPLATE_DIR environment variable
# If set, use that as the TEMPLATE_ROOT directory
# Otherwise, use "src" as the default
if [ -n "${DATALAB_ANSIBLE_TEMPLATE_DIR:-}" ]; then
    TEMPLATE_ROOT="$DATALAB_ANSIBLE_TEMPLATE_DIR"
else
    TEMPLATE_ROOT="src"
fi
UPSTREAM="$TEMPLATE_ROOT/datalab-ansible-terraform"

SCRIPT="sync-ansible-upstream.sh"

# Paths that upstream has only for its own use, such as its CI workflows and Dependabot config.
# Deployments made from the template start with copies, so the end of each sync offers to
# remove them, as it does for files that upstream does not have.
UPSTREAM_ONLY=(".github/")

# Without this check, git commands in an uninitialised submodule would silently run
# against the deployment repository instead.
if [ ! -f "$UPSTREAM/$SCRIPT" ]; then
    echo "Error: $UPSTREAM/$SCRIPT not found. Run this from the root of the deployment," >&2
    echo "after 'git submodule update --init $UPSTREAM'." >&2
    exit 1
fi

# The sync commits everything that is staged, so stop if anything else already is, e.g., the
# removals from the end of a previous sync. Changes to this script are left out, as an older
# copy stages them when it updates itself, before running this one.
if ! git diff --cached --quiet -- . ":(exclude)$SCRIPT"; then
    echo "Error: there are staged changes, which the sync would commit along with its own." >&2
    echo "Commit or unstage them first (see 'git status')." >&2
    exit 1
fi

# A deployment made from the template starts with the submodule wherever upstream had pinned
# it, which may be several releases old, so offer to move it to the latest release first.
check_latest_release() {
    local latest current answer
    if ! git -C "$UPSTREAM" fetch --quiet --tags 2>/dev/null; then
        echo "Warning: could not fetch tags in $UPSTREAM, so not checking for a newer release." >&2
        return 0
    fi
    # The newest vX.Y.Z tag, skipping pre-releases
    latest=$(git -C "$UPSTREAM" tag --list 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)
    # Nothing to do without releases, or when already at (or after) the latest one
    if [ -z "$latest" ] || git -C "$UPSTREAM" merge-base --is-ancestor "$latest" HEAD; then
        return 0
    fi
    current=$(git -C "$UPSTREAM" describe --tags --always)
    echo "$UPSTREAM is at $current, but the latest upstream release is $latest."
    read -r -p "Check out $latest before continuing? [Y/n] " answer || answer=n
    case "$answer" in
        n | N) echo "Continuing with $current." ;;
        *)
            git -C "$UPSTREAM" checkout --quiet "$latest"
            echo "Checked out $latest in $UPSTREAM."
            ;;
    esac
}

if [ -z "${SYNC_SKIP_RELEASE_CHECK:-}" ]; then
    check_latest_release
    # Not again when the script re-runs itself below
    export SYNC_SKIP_RELEASE_CHECK=1
fi

# Update this script before anything else, so that the rest runs as the new version.
# rsync replaces the file rather than writing into it, so this is safe while it is running.
# The copies are then identical, so the new version does not do this again.
if ! cmp -s "$UPSTREAM/$SCRIPT" "$SCRIPT"; then
    echo "Updating $SCRIPT from upstream: choose which of its changes to stage."
    rsync -a --checksum "$UPSTREAM/$SCRIPT" "$SCRIPT"
    if git ls-files --error-unmatch -- "$SCRIPT" > /dev/null 2>&1; then
        git add -p -- "$SCRIPT"
    else
        git add -- "$SCRIPT"
    fi
    echo "Continuing with the updated $SCRIPT."
    exec bash "./$SCRIPT" "$@"
fi

# Succeeds if $1 is expected to exist only in the deployment, so clean_files should not list it.
is_deployment_file() {
    case "$1" in
        # Submodules, plugins, patches and public/custom
        src/* | "$TEMPLATE_ROOT"/*) return 0 ;;
        # Inventories, variables and secrets
        ansible/inventory* | ansible/vaults/* | ansible/group_vars/* | ansible/host_vars/*) return 0 ;;
        # The deployment's own notes and infrastructure
        deployment-notes/* | terraform/*) return 0 ;;
    esac
    return 1
}

# Succeeds if $1 is under one of UPSTREAM_ONLY.
is_upstream_only() {
    local prefix
    for prefix in "${UPSTREAM_ONLY[@]}"; do
        [[ "$1" == "$prefix"* ]] && return 0
    done
    return 1
}

# List the tracked files that upstream does not have, or that are upstream-only, then ask
# about removing each one.
# Only tracked files are considered, so anything removed can be restored from git.
clean_files() {
    local path deleted answer removed=0
    local extra=()
    while IFS= read -r -d '' path; do
        is_deployment_file "$path" && continue
        if is_upstream_only "$path" || ! git -C "$UPSTREAM" cat-file -e "HEAD:$path" 2>/dev/null; then
            extra+=("$path")
        fi
    done < <(git ls-files -z)

    if [ ${#extra[@]} -eq 0 ]; then
        echo "No files to clean up: upstream has all of the files that it should."
        return
    fi

    echo "Files that are not in the upstream template, or are only for upstream's use:"
    for path in "${extra[@]}"; do
        # Tell apart leftovers from upstream and files that were added locally
        deleted=$(git -C "$UPSTREAM" log -1 --diff-filter=D --no-renames --format='%h, %cs' HEAD -- ":(literal)$path")
        if is_upstream_only "$path"; then
            echo "  $path (only for upstream's use)"
        elif [ -n "$deleted" ]; then
            echo "  $path (deleted upstream in $deleted)"
        else
            echo "  $path (no deletion found in upstream's history, so probably added locally)"
        fi
    done
    echo

    for path in "${extra[@]}"; do
        # Anything but an explicit yes keeps the file; s (or q) or end of input keeps the rest
        read -r -p "Remove $path? [y/N/s(kip the rest)] " answer || { echo; break; }
        case "$answer" in
            y | Y)
                # git rm refuses to remove files with uncommitted changes, which would be lost
                if git rm -q -- ":(literal)$path"; then
                    removed=$((removed + 1))
                else
                    echo "Kept $path."
                fi
                ;;
            s | S | q | Q) break ;;
        esac
    done

    echo "Removed $removed file(s)."
    if [ "$removed" -gt 0 ]; then
        echo "The removals are staged but not committed: review them with 'git status', then commit."
        echo "To undo one, run 'git restore --staged --worktree <file>'."
    fi
}


commit=$(cd src/datalab-ansible-terraform && git describe --tags)

# Files owned by the upstream template (other than this script, which is already updated).
# Deployment-specific files (vaults, inventory, deployment-notes/) are never synced;
# CHECKLIST.md is merged rather than overwritten, see below.
rsync --exclude vaults --exclude inventory.yml -avr "$UPSTREAM/apply-patches.sh" "$UPSTREAM/Makefile" "$UPSTREAM/.vault-pass.sh" "$UPSTREAM/README.md" "$UPSTREAM/pyproject.toml" "$UPSTREAM/uv.lock" "$UPSTREAM/zensical.toml" "$UPSTREAM/ansible" .
# docs/ is fully owned by upstream, so also remove pages that were removed upstream.
# docs/reference is generated locally by `make docs` and is left alone.
rsync --delete --exclude reference -avr "$UPSTREAM/docs/" docs/
chmod u+x ./.vault-pass.sh

# Ignore built docs
for pattern in "site/" "docs/reference/" ".ansible/"; do
    grep -qxF "$pattern" .gitignore 2>/dev/null || echo "$pattern" >> .gitignore
done

# CHECKLIST.md belongs to the deployment, but upstream adds items to it over time.
# Merge upstream's changes since the last sync, keeping local ticks and edits: the
# base is the checklist at the previously synced template version, "ours" is the
# local copy and "theirs" is the new upstream one.
previous=$(git rev-parse "HEAD:$UPSTREAM" 2>/dev/null || true)
if [ -n "$previous" ] && [ -f "$UPSTREAM/CHECKLIST.md" ] && [ -f CHECKLIST.md ]; then
    base=$(mktemp)
    if git -C "$UPSTREAM" show "$previous:CHECKLIST.md" > "$base" 2>/dev/null; then
        if git merge-file -L "your CHECKLIST.md" -L "checklist at last sync" -L "upstream CHECKLIST.md" \
               CHECKLIST.md "$base" "$UPSTREAM/CHECKLIST.md"; then
            echo "Merged any new checklist items from upstream into CHECKLIST.md."
        else
            echo "CHECKLIST.md has conflicts with upstream: resolve the conflict markers before committing."
        fi
    fi
    rm -f "$base"
fi

# The rsync above only adds and updates files, so also remove files under ansible/
# that upstream has deleted since the last sync (e.g., when roles were merged).
# A file is only removed if it is unchanged from upstream's copy at the last sync;
# local changes are kept, with a warning.
if [ -n "$previous" ]; then
    while IFS= read -r path; do
        [ -f "$path" ] || continue
        if git -C "$UPSTREAM" show "$previous:$path" 2>/dev/null | cmp -s - "$path"; then
            git rm -q --cached --ignore-unmatch -- "$path"
            rm -f -- "$path"
            echo "Removed $path, which was deleted upstream."
        else
            echo "Kept $path: it was deleted upstream but has local changes. Remove it if it is no longer needed."
        fi
    done < <(git -C "$UPSTREAM" diff --name-only --no-renames --diff-filter=D "$previous" HEAD -- ansible)
fi

git add -p ansible
git add $(git ls-files ansible --others --exclude-standard)
git add src/datalab-ansible-terraform apply-patches.sh docs zensical.toml pyproject.toml uv.lock .gitignore
# Nothing is staged when already in sync, which should still go on to the cleanup below
if git diff --cached --quiet; then
    echo "Nothing to commit: already in sync with $commit."
else
    git commit -m "Sync with upstream definitions from datalab-ansible-terraform $commit"
fi

# Offer to remove files that upstream does not have, e.g., requirements.* now that there is a
# uv.lock. Removals are staged on top of the sync commit, for review.
echo
clean_files
echo
echo "Review and commit any remaining changes to CHECKLIST.md, Makefile, README.md and .vault-pass.sh separately."
