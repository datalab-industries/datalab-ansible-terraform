---
title: Updating
---

# Updating

## Updating *datalab*

The deployed *datalab* version is the commit checked out in the `src/datalab` submodule.
To update it, check out the new tag, commit the submodule and redeploy:

```shell
cd src/datalab
git fetch --tags
git checkout <tag>
cd ../..
git commit src/datalab -m "Update datalab to <tag>"
make deploy
```

Read the [*datalab* release notes](https://github.com/datalab-org/datalab/releases) and check that backups work before updating.

The `datalab` folder on the server is synced to match `src/datalab` exactly, including any [local patches](patches.md), and files that are not in `src/datalab` are removed.
Only the files that the playbook manages itself are kept: the config and env files, plugins and `plugins.toml`, and `webapp/public/custom`.
The `files/` and `logs/` folders, which older versions of *datalab* kept inside the repository, are also left alone; move or remove them by hand if they are still there.

The submodule can point to a fork of *datalab* with custom changes.
Any Ansible rules or configuration those changes need must then be maintained alongside the fork.

Each deploy also pulls the latest versions of the base images that the containers are built from (e.g., `mongo:8-noble`), so a redeploy picks up their security updates.

[`dlmeta deploy`](dlmeta.md#updating-and-deploying-datalab) updates and deploys several deployments at once.

## Updating system packages and Docker

System packages, including Docker, are only upgraded by the `maintenance` tag:

```shell
make maintenance
```

Run it regularly, and before deploying a new *datalab* version, as the builds need a recent Docker Compose (see [Keeping Docker up to date](managed-hosts.md#keeping-docker-up-to-date)).
Upgrading Docker restarts the Docker daemon, and with it all containers.
The Docker package repository is configured by the `docker` tag.

On Ubuntu, unattended upgrades also run every night: package lists refresh around midnight, upgrades install around 01:00, and any required reboot follows at 02:00.
With [monitoring](monitoring.md#automatic-upgrade-monitoring) configured, failed upgrades and missed reboots can be alerted on.

On RHEL-family hosts, `make maintenance` stops before upgrading if the enabled dnf repositories offer no kernel at least as new as the newest installed one.
This means the OS repositories are gone or have stopped updating, e.g., because the server's subscription-manager registration has lapsed and only the install-media repositories remain.
dnf would otherwise upgrade only third-party packages such as Docker, and leave the OS and kernel unpatched.
The error says whether the server is registered; if it is not, the server administrator needs to re-register it.

## Syncing with the upstream template

The playbooks come from this template repository, included as the `src/datalab-ansible-terraform` submodule.
To update them to the latest release, run the sync script:

```shell
./sync-ansible-upstream.sh
```

The script first checks for a newer release of the template, and offers to check it out in the submodule.
This matters most in a new deployment made from the template, whose submodule starts at whatever version the template had pinned.
To sync a specific version instead, check it out in the submodule first and answer `n`:

```shell
cd src/datalab-ansible-terraform
git fetch --tags
git checkout <tag>
cd ../..
./sync-ansible-upstream.sh
```

The script then updates itself, and asks which of its own changes to stage.
It does not commit them at this point, and carries on as the new version even if they are declined.
Any that were staged are included in the commit at the end of the sync.

It then copies the upstream playbooks, `Makefile`, `README.md`, `pyproject.toml`, `uv.lock`, `.vault-pass.sh`, `apply-patches.sh`, `docs/` and `zensical.toml` into the deployment repository.
It asks for each change to the `ansible` directory, the `Makefile` and the script itself to be reviewed before staging it, which matters most when they have local changes.
It then commits them with `apply-patches.sh`, `docs/`, `zensical.toml`, `pyproject.toml`, `uv.lock` and the submodule update, so the history records exactly which version of the playbooks is running.
Changes to `README.md`, `.vault-pass.sh` and `CHECKLIST.md` are left uncommitted for review.

!!! note
    Copies of the script from before it could update itself stop partway through a sync to a newer template, as they try to copy `requirements.*`, which upstream no longer has.
    For the first sync after updating to this version, run the submodule's copy instead (as `dlmeta sync` does):
    ```shell
    bash src/datalab-ansible-terraform/sync-ansible-upstream.sh
    ```

Files that upstream has deleted from `ansible/` are removed too, unless they have local changes, in which case the script keeps them and says so.

The script never touches the vaults, the inventory or `deployment-notes/`, and does not copy `tools/` (see [Managing multiple deployments](dlmeta.md)).

Finally, it lists the tracked files that upstream does not have, such as `requirements.*` from before the switch to `uv.lock`, and those that are only for upstream's use, such as its GitHub workflows, and asks about removing each one (see [Removing leftover files](#removing-leftover-files)).
To see which deployments are behind the latest releases, and sync several at once, use [`dlmeta`](dlmeta.md).

### Accepting all upstream changes

To take every upstream change without reviewing each one:

```shell
./sync-ansible-upstream.sh --accept-changes
```

This suits deployments that keep no local changes to the playbooks.
Upstream's version replaces every synced file, including `README.md` and `.vault-pass.sh`, and all of them are committed.
Local changes that were already committed are overwritten; the script lists the files affected, and the old versions stay in the git history.

- The script stops only if a file it would overwrite or commit has unstaged changes, or is untracked. Other files do not matter, and are left out of the commits.
- Staged changes to synced files are first committed on their own, so that they can be restored. Other staged changes stay staged.
- `CHECKLIST.md` is still merged. It is committed too, unless there are conflicts to resolve.
- No file is deleted without asking, including those that upstream has deleted from `ansible/` and `docs/` (see [Removing leftover files](#removing-leftover-files)).

## Updating the Ansible environment

The Python packages that run the playbooks, including Ansible itself, are pinned in `uv.lock`, and the Ansible collections in `ansible/requirements.yml`.
Upstream updates them (with Dependabot for `uv.lock`), and a sync brings the new versions into the deployment.

Nothing else needs to be done after a sync:

- every `uv run`, which the `Makefile` uses for every command, first brings `.venv` in line with `uv.lock`,
- `make` reinstalls the collections in `.ansible/collections` whenever `ansible/requirements.yml` has changed.

`make install-ansible` does both straight away.

## Removing leftover files

A sync copies upstream's files, but only removes those that upstream has deleted from `ansible/` and `docs/`.
So at the end of each sync, after the commit, the script lists the other files that may be left over:

- every tracked file that upstream does not have, saying which ones upstream has deleted, e.g., `requirements.*` from before the switch to `uv.lock`, old CI workflows or roles left behind by earlier syncs,
- files under `.github/`, which upstream has only for its own use (its CI workflows, Dependabot config and code owners), but which deployments made from the template start with. Without the Dependabot config, a deployment no longer gets a pull request for every commit to the submodules. The list of such paths is `UPSTREAM_ONLY` at the top of the script.

Files that upstream has never had were probably added by the deployment, such as its own roles or CI workflows, so check them before removing them.

The script asks about each file in turn: `y` removes it, `n` or Enter keeps it, and `s` skips the rest.
Removals are then committed on their own, after the sync, with a message that lists them.
To restore a file, run `git checkout HEAD~1 -- <file>`.
Files with uncommitted changes are kept.
To clean up without updating, run the sync again: it commits nothing if the deployment is already in sync, then asks about the files.

Only files tracked by git are listed, and never those that belong to the deployment:

- `src/`, including plugins, patches and `src/public/custom`,
- inventories (`ansible/inventory*`), `ansible/vaults/`, `ansible/group_vars/` and `ansible/host_vars/`,
- `deployment-notes/` and `terraform/`.

## Keeping the checklist up to date

The [deployment checklist](checklist.md) belongs to the deployment, so the sync script does not overwrite it.
Instead, it merges upstream's changes into the local copy, three ways:

- the base is the checklist at the version of the template last synced,
- one side is the local copy, with its ticks, removals and additions,
- the other side is the new upstream checklist.

New upstream items are added and local edits are kept.
If both sides changed the same lines, the script leaves conflict markers and says so, and they need resolving before committing.

Check the result with `git diff CHECKLIST.md` after each sync.
