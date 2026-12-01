#!/bin/bash
# Sync this deployment with the upstream template in src/datalab-ansible-terraform.
#
# Usage:
#   ./sync-ansible-upstream.sh [--clean]
#
#   --clean   instead of syncing, list the tracked files that the upstream template does
#             not have, and ask whether to remove each one. Files that belong to the
#             deployment are never listed (see is_deployment_file). Removals are staged
#             but not committed.
#
# Either way, the script first updates itself from upstream, asks which of its own changes
# to stage (without committing them), and then continues as the new version.
set -e -u -o pipefail

clean=false
for arg in "$@"; do
    case "$arg" in
        --clean) clean=true ;;
        *)
            echo "Usage: $0 [--clean]" >&2
            exit 1
            ;;
    esac
done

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

# Without this check, git commands in an uninitialised submodule would silently run
# against the deployment repository instead.
if [ ! -f "$UPSTREAM/$SCRIPT" ]; then
    echo "Error: $UPSTREAM/$SCRIPT not found. Run this from the root of the deployment," >&2
    echo "after 'git submodule update --init $UPSTREAM'." >&2
    exit 1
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

# Succeeds if $1 is expected to exist only in the deployment, so --clean should not list it.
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

# List the tracked files that upstream does not have, then ask about removing each one.
# Only tracked files are considered, so anything removed can be restored from git.
clean_files() {
    local path deleted answer removed=0
    local extra=()
    while IFS= read -r -d '' path; do
        is_deployment_file "$path" && continue
        git -C "$UPSTREAM" cat-file -e "HEAD:$path" 2>/dev/null || extra+=("$path")
    done < <(git ls-files -z)

    if [ ${#extra[@]} -eq 0 ]; then
        echo "No files to clean up: upstream has all of the files that it should."
        return
    fi

    echo "Files that are not in the upstream template:"
    for path in "${extra[@]}"; do
        # Tell apart leftovers from upstream and files that were added locally
        deleted=$(git -C "$UPSTREAM" log -1 --diff-filter=D --no-renames --format='%h, %cs' HEAD -- ":(literal)$path")
        if [ -n "$deleted" ]; then
            echo "  $path (deleted upstream in $deleted)"
        else
            echo "  $path (no deletion found in upstream's history, so probably added locally)"
        fi
    done
    echo

    for path in "${extra[@]}"; do
        # Anything but an explicit yes keeps the file; q or end of input stops
        read -r -p "Remove $path? [y/N/q] " answer || { echo; break; }
        case "$answer" in
            y | Y)
                # git rm refuses to remove files with uncommitted changes, which would be lost
                if git rm -q -- ":(literal)$path"; then
                    removed=$((removed + 1))
                else
                    echo "Kept $path."
                fi
                ;;
            q | Q) break ;;
        esac
    done

    echo "Removed $removed file(s)."
    if [ "$removed" -gt 0 ]; then
        echo "The removals are staged but not committed: review them with 'git status', then commit."
        echo "To undo one, run 'git restore --staged --worktree <file>'."
    fi
}

if [ "$clean" = true ]; then
    clean_files
    exit 0
fi

commit=$(cd src/datalab-ansible-terraform && git describe --tags)

# Files owned by the upstream template (other than this script, which is already updated).
# Deployment-specific files (vaults, inventory, deployment-notes/) are never synced;
# CHECKLIST.md is merged rather than overwritten, see below.
rsync --exclude vaults --exclude inventory.yml -avr "$UPSTREAM/apply-patches.sh" "$UPSTREAM/Makefile" "$UPSTREAM/.vault-pass.sh" "$UPSTREAM/README.md" "$UPSTREAM/requirements.in" "$UPSTREAM/requirements.txt" "$UPSTREAM/zensical.toml" "$UPSTREAM/ansible" .
# docs/ is fully owned by upstream, so also remove pages that were removed upstream.
# docs/reference is generated locally by `make docs` and is left alone.
rsync --delete --exclude reference -avr "$UPSTREAM/docs/" docs/
chmod u+x ./.vault-pass.sh

# Ignore built docs
for pattern in "site/" "docs/reference/"; do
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
git add src/datalab-ansible-terraform apply-patches.sh docs zensical.toml .gitignore
git commit -m "Sync with upstream definitions from datalab-ansible-terraform $commit"
echo "Review and commit any remaining changes to CHECKLIST.md, Makefile, README.md, requirements.* and .vault-pass.sh separately."
