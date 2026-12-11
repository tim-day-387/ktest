#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only

#
# Gerrit Universal Reviewer Daemon
# ~~~~~~ ~~~~~~~~~~ ~~~~~~~~ ~~~~~~
#
# * Watch for new change revisions in a gerrit instance.
# * Pass new revisions through builders and testers
# * POST reviews back to gerrit based on results
#
# Copyright (c) 2014, Intel Corporation.
#
# Copyright (c) 2025, Amazon and/or its affiliates. All rights reserved.
# Use is subject to license terms.
#
# Author: John L. Hammond <john.hammond@intel.com>
# Modified for ktest: Timothy Day <timday@amazon.com>
#

import logging
import json
import os
import sys
import requests
import time
import getpass
import urllib.parse
from datetime import datetime
import dateutil.parser
import shutil
import subprocess
import resource

GERRIT_HOST = "review.whamcloud.com"
GERRIT_PROJECT = "fs/lustre-release"
GERRIT_BRANCH = "master"
GERRIT_USERNAME = os.getenv("GERRIT_USERNAME")
GERRIT_PASSWORD = os.getenv("GERRIT_PASSWORD")
OUTPUT_DIR = "/var/www/ci-lustre/upstream-patch-review"
KTEST_DIR = "/home/ktest/ktest"
# Host path of the podman socket, mounted at the same path inside this
# container by `pk deploy` so bind-mount sources pk hands to podman resolve
# correctly on the host.
PODMAN_SOCKET = os.environ["PODMAN_SOCKET"]
LUSTRE_SOURCE = "/home/ktest/git/lustre-release"
HOSTING_MODE = os.environ["HOSTING_MODE"]
IGNORE_OLDER_THAN_DAYS = 60
BRANCH_CONFIG_PATH = os.path.join(KTEST_DIR, "ci-lustre/branch-ci.json")
CHANGES_REFRESH_INTERVAL = 60 * 30
COVERITY_REFRESH_INTERVAL = 60 * 60


def _now():
    """_"""
    return int(time.time())


def load_branch_config():
    """
    Load the list of branches and their test groups from the config file.

    The config is a JSON list of objects, each with:
      - "branch":  name of the branch to watch (e.g. "master")
      - "repo":    git repository URL to fetch the branch from
      - "subject": human-readable description shown on the status site
      - "groups":  list of job groups to run when the branch updates

    A group is either a bare group name, or an object with:
      - "group":    the group name
      - "requires": a path, relative to the Lustre checkout, that must
                    exist on the branch for the group to run; when it
                    is missing the group is recorded as SKIP instead

    Every time a branch's head advances, each of its groups is run as a
    separate pk invocation (and shows up as a separate row). Groups are
    normalized to the object form here.

    Returns a list of branch dicts, or an empty list if the config is
    missing or malformed.
    """
    try:
        with open(BRANCH_CONFIG_PATH, "r") as f:
            branches = json.load(f)
    except (IOError, json.JSONDecodeError) as e:
        logging.error(f"Failed to load branch config {BRANCH_CONFIG_PATH}: {e}")
        return []

    for branch in branches:
        branch["groups"] = [
            normalize_group(group) for group in branch.get("groups", [])
        ]

    return branches


def normalize_group(group):
    """
    Return a branch group entry as {"group": name, "requires": path},
    with "requires" None when the group is unconditional.
    """
    if isinstance(group, str):
        return {"group": group, "requires": None}

    return {"group": group["group"], "requires": group.get("requires")}


def group_requirement_met(group):
    """
    True if the group's "requires" path exists in the checked-out Lustre
    tree, or the group has no requirement.
    """
    requires = group.get("requires")

    if not requires:
        return True

    return os.path.exists(os.path.join(LUSTRE_SOURCE, requires))


def run_recorded(storage_key):
    """
    Return True if metadata_store.json holds an entry for storage_key,
    i.e. pk got as far as running the jobs and recording their results.
    """
    store_path = os.path.join(OUTPUT_DIR, "metadata_store.json")

    try:
        with open(store_path, "r") as f:
            return storage_key in json.load(f)
    except (IOError, json.JSONDecodeError):
        return False


def write_skipped_run(storage_key, change_id, subject, reason):
    """
    Record a branch group that was not run as a SKIP entry in
    metadata_store.json, under the same key pk would have used.

    The entry carries no result* keys, so the status site shows SKIP
    rather than PASS or FAIL, and its change_id is the branch name so
    load_history() treats the group as reviewed at this commit.
    """
    store_path = os.path.join(OUTPUT_DIR, "metadata_store.json")

    try:
        with open(store_path, "r") as f:
            store = json.load(f)
    except (IOError, json.JSONDecodeError):
        store = {}

    store[storage_key] = {
        "patch_revision": storage_key,
        "time_stamp": str(_now()),
        "total_runtime": "0",
        "change_id": change_id,
        "subject": subject,
        "skipped": "True",
        "skip_reason": reason,
    }

    temp_path = store_path + ".tmp"

    with open(temp_path, "w") as f:
        json.dump(store, f, indent=2)
    os.chmod(temp_path, 0o644)  # Make readable by nginx
    os.replace(temp_path, store_path)


def get_branch_head(repo_url, branch_name):
    """
    Fetch a branch and describe its head commit.

    Args:
        repo_url: Git repository URL to fetch the branch from
        branch_name: Name of the branch (e.g., 'master', 'master-next')

    Returns:
        A dict with the head's "hash", "commit_time" (committer date as
        a unix timestamp) and "commit_subject", or None if the fetch
        fails
    """
    try:
        # Fetch the branch from the configured repository
        fetch_cmd = f"cd {LUSTRE_SOURCE} && git fetch {repo_url} {branch_name}"
        subprocess.run(fetch_cmd, shell=True, check=True, capture_output=True)

        # Describe the just-fetched branch head, one field per line
        log_cmd = f"cd {LUSTRE_SOURCE} && git log -1 --format=%H%n%ct%n%s FETCH_HEAD"
        result = subprocess.run(
            log_cmd, shell=True, check=True, capture_output=True, text=True
        )
        git_hash, commit_time, subject = result.stdout.split("\n", 2)
        return {
            "hash": git_hash,
            "commit_time": int(commit_time),
            "commit_subject": subject.strip()[:90],
        }
    except (subprocess.CalledProcessError, ValueError) as e:
        logging.error(
            f"Failed to get branch head for {branch_name} from {repo_url}: {e}"
        )
        return None


def load_branch_status():
    """
    Load the branch list from the last branch_status.json written, or
    an empty list if there is none yet.
    """
    status_path = os.path.join(OUTPUT_DIR, "branch_status.json")

    try:
        with open(status_path, "r") as f:
            return json.load(f).get("branches", [])
    except (IOError, json.JSONDecodeError, AttributeError):
        return []


def write_branch_status(heads):
    """
    Write branch_status.json for the status site's branch summary.

    heads is a list of branch config dicts, each with the "head" dict
    from poll_branch_heads() merged in. The site pairs this with the
    branch runs in metadata_store.json to show when each branch last
    moved versus when ktest last tested it.
    """
    status = {
        "branches": [{"branch": b["branch"], **b["head"]} for b in heads],
    }

    status_path = os.path.join(OUTPUT_DIR, "branch_status.json")
    temp_path = status_path + ".tmp"

    with open(temp_path, "w") as f:
        json.dump(status, f, indent=2)
    os.chmod(temp_path, 0o644)  # Make readable by nginx
    os.replace(temp_path, status_path)


class Reviewer(object):
    """
    * Poll gerrit instance for updates to changes matching project and branch.
    * Run the lustre-ci jobs on each new patch.
    * Track reviewed revisions in metadata_store.json.
    """

    def __init__(self, host, project, branch, username, password):
        self.host = host
        self.project = project
        self.branch = branch
        self.auth = requests.auth.HTTPBasicAuth(username, password)
        self.logger = logging.getLogger(__name__)
        self.history = set()
        self.request_timeout = 30
        self.post_interval = 30
        self.update_interval = 30
        self.push_interval = 240
        self.last_push = 0
        self.branch_review_interval = 60 * 60 * 12
        self.last_branch_review = 0
        self.branch_poll_interval = 60 * 10
        self.last_branch_poll = 0
        self.branch_heads = []
        # A patch review runs one job group; a branch review runs each
        # of its groups in turn, and a group like config builds a dozen
        # kernels in parallel, so it needs much longer than a patch.
        self.patch_timeout = 60 * 20
        self.branch_group_timeout = 60 * 90

    def _debug(self, msg, *args):
        """_"""
        self.logger.debug(msg, *args)

    def _error(self, msg, *args):
        """_"""
        self.logger.error(msg, *args)

    def _url(self, path):
        """_"""
        return "https://" + self.host + "/a" + path

    def _get(self, path):
        """
        GET path return Response.
        """
        url = self._url(path)
        try:
            res = requests.get(url, auth=self.auth, timeout=self.request_timeout)
        except Exception as exc:
            self._error("cannot GET '%s': exception = %s", url, str(exc))
            return None

        if res.status_code != requests.codes.ok:
            self._error(
                "cannot GET '%s': reason = %s, status_code = %d",
                url,
                res.reason,
                res.status_code,
            )
            return None

        return res

    def load_history(self):
        """
        Load review history from metadata_store.json.
        Reads the JSON file directly to determine which patches have been reviewed.
        """
        metadata_store_path = os.path.join(OUTPUT_DIR, "metadata_store.json")
        metadata = {}

        if os.path.exists(metadata_store_path):
            try:
                with open(metadata_store_path, "r") as f:
                    metadata = json.load(f)
            except (json.JSONDecodeError, IOError) as e:
                self._debug(f"Failed to load metadata store: {e}")
                metadata = {}

        # Derive history from metadata
        for git_hash, hash_data in metadata.items():
            change_id = hash_data.get("change_id")

            if change_id and git_hash:
                self.history.add(change_id + " " + git_hash)

        self._debug("load_history: history size = %d", len(self.history))

    def write_history(self, change_id, revision):
        """
        Add review record to the in-memory history.
        All persistent data is stored in metadata_store.json.
        """
        self.history.add(change_id + " " + revision)

    def in_history(self, change_id, revision):
        """
        Return True if change_id/revision was already reviewed.
        """
        return change_id + " " + revision in self.history

    def get_changes(self, query):
        """
        GET a list of ChangeInfo()s for all changes matching query.

        {'status':'open', '-age':'60m'} =>
          GET /changes/?q=project:...+status:open+-age:60m&o=CURRENT_REVISION =>
            [ChangeInfo()...]
        """
        query = dict(query)
        query["project"] = urllib.parse.quote(self.project, safe="")
        branches = "branch:" + urllib.parse.quote(self.branch, safe="") + "+"

        path = (
            "/changes/?q="
            + branches
            + "+".join(k + ":" + v for k, v in query.items())
            + "&o=CURRENT_REVISION&o=CURRENT_COMMIT&o=CURRENT_FILES"
        )
        res = self._get(path)
        if not res:
            return []

        # Gerrit uses " )]}'" to guard against XSSI.
        return json.loads(res.content[5:])

    @staticmethod
    def run_script(command, timeout_seconds=500):
        start_time = time.time()

        try:
            pipe = subprocess.run(
                command,
                shell=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                preexec_fn=os.setsid,
                timeout=timeout_seconds,
            )

            out = pipe.stdout
            returncode = pipe.returncode
        except subprocess.TimeoutExpired as e:
            out = e.stdout if e.stdout else b""
            returncode = -1

        elapsed_time = int(time.time() - start_time)
        out = out.decode("utf8", errors="strict").strip()

        if returncode != 0:
            logging.error(f"Command failed with return code {returncode}: {command}")
            if out:
                logging.error(f"Output:\n{out}")

        return out, returncode, elapsed_time

    def run_tests(self, job_name, change_id, git_hash, subject, timeout_seconds):
        # Build pk command with socket parameter and output flags
        # pk writes directly to OUTPUT_DIR with metadata_store.json
        # Note: change_id already contains git_hash (format: {raw_change_id}_{git_hash})
        socket_arg = f"--podman-socket unix://{PODMAN_SOCKET}"
        # Escape subject for shell (replace quotes)
        escaped_subject = subject.replace("'", "'\\''") if subject else ""
        output_args = f"--output {OUTPUT_DIR} --git-hash {git_hash} --change-id {change_id} --subject '{escaped_subject}'"
        command = f"cd {KTEST_DIR} && ./pk {socket_arg} --shared-filesystem /tmp --tarball-input job {job_name} {output_args}"

        _, returncode, _ = Reviewer.run_script(
            command, timeout_seconds=timeout_seconds
        )

        # pk records every run it starts in metadata_store.json, under
        # git_hash. No entry means it gave up before running anything
        # (e.g. environment validation failed), so the caller must not
        # count this revision as reviewed. A timed out run did start, and
        # retrying it would only time out again.
        if returncode == -1 or run_recorded(git_hash):
            return True

        logging.error(f"pk recorded no results for {git_hash}; will retry")
        return False

    def checkout_patch(self, change):
        revision = change.get("current_revision")

        try:
            ref = change["revisions"][revision]["ref"]
        except:
            ref = change["id"]

        command = (
            f"cd {LUSTRE_SOURCE} ; git fetch https://"
            + GERRIT_HOST
            + "/"
            + GERRIT_PROJECT
            + " "
            + ref
            + " && git checkout FETCH_HEAD"
        )
        return Reviewer.run_script(command)

    def checkout_branch(self, repo_url, branch_name):
        command = (
            f"cd {LUSTRE_SOURCE} ; git fetch {repo_url} {branch_name}"
            " && git checkout FETCH_HEAD"
        )
        return Reviewer.run_script(command)

    def analyze_patch(self, change):
        revision = change.get("current_revision")

        try:
            raw_change_id = change["id"].split("~", 1)[1]
        except:
            raw_change_id = change["id"]

        change_id = raw_change_id + "_" + revision
        subject = change.get("subject", "")
        subject = subject[:90]

        self.checkout_patch(change)
        ran = self.run_tests(
            "lustre-ci", change_id, revision, subject, self.patch_timeout
        )

        copy_static_site()

        return ran

    def change_needs_review(self, change):
        """
        * Bail if the change isn't open (status is not 'NEW').
        * Bail if we've already reviewed the current revision.
        """
        status = change.get("status")
        if status != "NEW":
            self._debug("change_needs_review: status = %s", status)
            return False

        current_revision = change.get("current_revision")
        if not current_revision:
            return False

        # Reject too old ones
        date_created = dateutil.parser.parse(
            change["revisions"][str(current_revision)]["created"]
        )
        if abs(datetime.now() - date_created).days > IGNORE_OLDER_THAN_DAYS:
            self._debug(
                "change_needs_review: current_revision = '%s' created too long ago",
                current_revision,
            )
            return False

        # Have we already checked this revision?
        if self.in_history(change["id"], current_revision):
            return False

        self._debug("change_needs_review: current_revision = '%s'", current_revision)

        return True

    def review_change(self, change):
        current_revision = change.get("current_revision")
        user = getpass.getuser()
        pid = os.getpid()

        self._debug(
            f'analyze patch as {user}/{pid}: change = {change["id"]}, subject = "{change.get("subject", "")}", current_revision = "{current_revision}"'
        )

        self.podman_reset()
        if self.analyze_patch(change):
            self.write_history(change["id"], current_revision)

    def update(self):
        self.check_for_branches()
        self.poll_branch_heads()

        open_changes = self.get_changes(
            {"status": "open", "-age": "48h", "-label": "Code-Review=-2"}
        )

        # Sort the list backwards so we get newer changes first.
        # Useful if there's a patchset so we start with the tail end of it
        # to get a quicker reading of the health of the entire thing
        for change in sorted(open_changes, key=lambda x: x["_number"], reverse=True):
            if self.change_needs_review(change):
                self.review_change(change)
                self.git_commit_and_push()

                # Pause between patches.
                time.sleep(self.post_interval)

        self.git_commit_and_push()

    def run_branch_group(self, branch_name, git_hash, subject, group):
        """
        Run a single test group against a branch head.

        Each (branch, group) run is stored under its own metadata key,
        "{git_hash}_{group}", so it shows up as a separate row on the
        status site. The change_id is prefixed with the branch name and
        suffixed with that same key so that, on restart, load_history()
        reconstructs the identical history entry that in_history() checks.
        """
        storage_key = f"{git_hash}_{group}"
        change_id = f"{branch_name}_{storage_key}"
        group_subject = f"[{group}] {subject}"[:90]

        self.podman_reset()
        return self.run_tests(
            group, change_id, storage_key, group_subject, self.branch_group_timeout
        )

    def skip_branch_group(self, branch_name, git_hash, subject, group, requires):
        """
        Record a SKIP row for a group whose required file is missing on
        the branch, keyed exactly as run_branch_group() would key a run.
        """
        storage_key = f"{git_hash}_{group}"
        group_subject = f"[{group}] {subject}"[:90]
        reason = f"{requires} not present on branch {branch_name}"

        self._debug(f"SKIP branch {branch_name} group {group}: {reason}")
        write_skipped_run(storage_key, branch_name, group_subject, reason)

    def poll_branch_heads(self, force=False):
        """
        Fetch every watched branch head and publish branch_status.json.

        Runs far more often than the branch tests so the site can show
        when a branch was last pushed to: a head is "updated" the first
        time this poll sees it at a new hash. Between polls (and across
        restarts) the previous file is the memory, so a head first seen
        with no record falls back to its commit date. Returns the list
        of branch config dicts with their "head" merged in.
        """
        if not force and _now() - self.last_branch_poll < self.branch_poll_interval:
            return self.branch_heads

        previous = {b["branch"]: b for b in load_branch_status()}
        heads = []

        for branch in load_branch_config():
            branch_name = branch.get("branch")
            repo_url = branch.get("repo")
            groups = branch.get("groups", [])

            if not branch_name or not repo_url or not groups:
                continue

            head = get_branch_head(repo_url, branch_name)

            if head is None:
                self._error(
                    f"Failed to get git hash for branch {branch_name}, skipping"
                )
                continue

            old = previous.get(branch_name)

            if old and old.get("hash") == head["hash"]:
                head["updated_time"] = old.get("updated_time", head["commit_time"])
            elif old:
                head["updated_time"] = _now()
                self._debug(f"Branch {branch_name} moved to {head['hash']}")
            else:
                head["updated_time"] = head["commit_time"]

            heads.append({**branch, "head": head})

        write_branch_status(heads)

        self.branch_heads = heads
        self.last_branch_poll = _now()

        return heads

    def check_for_branches(self):
        if _now() - self.last_branch_review < self.branch_review_interval:
            return

        all_ran = True

        for branch in self.poll_branch_heads(force=True):
            branch_name = branch["branch"]
            repo_url = branch["repo"]
            subject = branch.get("subject", "")
            groups = branch["groups"]
            git_hash = branch["head"]["hash"]

            # Only run the groups we haven't already tested at this commit.
            pending = [
                entry
                for entry in groups
                if not self.in_history(branch_name, f"{git_hash}_{entry['group']}")
            ]

            if not pending:
                self._debug(f"Branch {branch_name} at {git_hash} already reviewed")
                continue

            # Check out the branch head once, then run each group separately.
            self.checkout_branch(repo_url, branch_name)

            for entry in pending:
                group = entry["group"]

                # A gated group only runs when the branch carries the
                # file it needs (e.g. copy-builtin for the config
                # group); otherwise it gets a SKIP row for this commit.
                # A group that pk never started stays out of the history,
                # so the next pass picks it up again.
                if not group_requirement_met(entry):
                    self.skip_branch_group(
                        branch_name, git_hash, subject, group, entry["requires"]
                    )
                    ran = True
                else:
                    self._debug(
                        f"Reviewing branch {branch_name} group {group} at commit {git_hash}"
                    )
                    ran = self.run_branch_group(
                        branch_name, git_hash, subject, group
                    )

                if ran:
                    self.write_history(branch_name, f"{git_hash}_{group}")
                else:
                    all_ran = False

                copy_static_site()
                self.git_commit_and_push()

        # Leave the interval unarmed while a group is still owed a run, so
        # the next update() retries it rather than waiting out the interval.
        if not all_ran:
            self._error("some branch groups did not run; will retry")
            return

        self.last_branch_review = _now()

        self._debug("successfully reviewed branches")

    def podman_reset(self):
        socket_arg = f"--podman-socket unix://{PODMAN_SOCKET}"
        command = f"cd {KTEST_DIR} && ./pk {socket_arg} stop"
        subprocess.run(command, shell=True)

    def git_commit_and_push(self):
        """
        Commit and push all uncommitted changes in the static-site repository.
        """
        # Only push to GitHub if in github-pages mode
        if HOSTING_MODE != "github-pages":
            return

        if _now() - self.last_push < self.push_interval:
            return

        message = "Update review status"

        try:
            # Ensure we're in the right directory
            cwd = os.getcwd()
            os.chdir(OUTPUT_DIR)

            # Check if this is a git repo
            subprocess.run(
                ["git", "rev-parse", "--is-inside-work-tree"],
                check=True,
                capture_output=True,
            )

            # Stage all changes
            subprocess.run(["git", "add", "-A"], check=True)

            # Check if there’s anything to commit
            diff_result = subprocess.run(["git", "diff", "--cached", "--quiet"])
            if diff_result.returncode == 0:
                self._debug("no changes to commit")
                return

            # Get the list of staged files
            staged_files = subprocess.check_output(
                ["git", "diff", "--cached", "--name-only"], text=True
            ).splitlines()

            # Skip if the only staged file is status.txt
            skip_only = {"status.txt"}

            if set(staged_files).issubset(skip_only):
                self._debug("only status.txt changed, skipping commit")
                return

            # Commit
            subprocess.run(
                [
                    "git",
                    "commit",
                    "--author",
                    "John Ktest <john@ktest.com>",
                    "-m",
                    message,
                ],
                check=True,
            )

            # Push to origin/main
            subprocess.run(["git", "push", "origin", "main"], check=True)

            self.last_push = _now()

            self._debug("changes committed and pushed successfully")

        except subprocess.CalledProcessError as e:
            self._debug(f"git command failed: {e}")
        finally:
            os.chdir(cwd)

    def run(self):
        self.load_history()

        while True:
            self.update()
            time.sleep(self.update_interval)
            copy_static_site()


def print_Status_to_HTML():
    command = "cd /home/ktest/ktest ; ./ci-lustre/generate-status"

    log_str, _, _ = Reviewer.run_script(command)

    status_path = os.path.join(OUTPUT_DIR, "status.txt")

    with open(status_path, "w", encoding="utf-8") as f:
        f.write(log_str)
    os.chmod(status_path, 0o644)  # Make readable by nginx

    print(f"Wrote {status_path}")


last_changes_refresh = 0
last_coverity_refresh = 0


def refresh_coverity_status():
    """
    Scrape the public Coverity Scan project page into
    coverity_status.json for the site's branch summary. Throttled: the
    page only reports the age of the last analyzed build as a phrase,
    which changes slowly.
    """
    global last_coverity_refresh

    if _now() - last_coverity_refresh < COVERITY_REFRESH_INTERVAL:
        return

    command = f"cd {KTEST_DIR} && ./tools/coverity-status --output '{OUTPUT_DIR}'"

    _, returncode, _ = Reviewer.run_script(command, timeout_seconds=120)

    if returncode == 0:
        last_coverity_refresh = _now()


def refresh_gerrit_changes():
    """
    Scrape the open Gerrit changes into gerrit_changes.json for the
    static site's Patches page. The site joins this list against
    metadata_store.json to mark changes as tested or untested by
    ktest. Throttled since the full open-change list moves slowly.
    """
    global last_changes_refresh

    if _now() - last_changes_refresh < CHANGES_REFRESH_INTERVAL:
        return

    changes_path = os.path.join(OUTPUT_DIR, "gerrit_changes.json")
    command = (
        f"cd {KTEST_DIR} && ./pk patch-status"
        f" --gerrit 'https://{GERRIT_HOST}'"
        f" --project '{GERRIT_PROJECT}'"
        f" --branch '{GERRIT_BRANCH}'"
        f" --output '{OUTPUT_DIR}'"
    )

    _, returncode, _ = Reviewer.run_script(command, timeout_seconds=300)

    if returncode == 0 and os.path.exists(changes_path):
        os.chmod(changes_path, 0o644)  # Make readable by nginx
        last_changes_refresh = _now()


def copy_static_site():
    """
    Copy the static site files to OUTPUT_DIR.
    The static site is a single-page application that reads metadata_store.json
    and .log files to render the test results.
    """
    # Copy all files from static-site directory
    static_site_dir = os.path.join(KTEST_DIR, "ci-lustre/static-site")

    if os.path.exists(static_site_dir):
        for filename in os.listdir(static_site_dir):
            src_path = os.path.join(static_site_dir, filename)
            if os.path.isfile(src_path):
                dest_path = os.path.join(OUTPUT_DIR, filename)
                shutil.copy(src_path, dest_path)
                os.chmod(dest_path, 0o644)  # Make readable by nginx
                print(f"Copied {filename} to {OUTPUT_DIR}")
    else:
        logging.warning(f"Static site directory not found: {static_site_dir}")

    # Generate status.txt
    print_Status_to_HTML()

    # Refresh the open-change list for the Patches page
    refresh_gerrit_changes()

    # Refresh the Coverity Scan summary
    refresh_coverity_status()


if __name__ == "__main__":
    resource.setrlimit(resource.RLIMIT_NOFILE, (131072, 131072))
    logging.basicConfig(format="%(asctime)s %(message)s", level=logging.DEBUG)

    # Read credentials from environment variables
    if not GERRIT_USERNAME or not GERRIT_PASSWORD:
        logging.error(
            "Missing Gerrit credentials. Set GERRIT_USERNAME and GERRIT_PASSWORD environment variables"
        )
        sys.exit(1)

    logging.info("Using Gerrit credentials from environment variables")

    reviewer = Reviewer(
        GERRIT_HOST,
        GERRIT_PROJECT,
        GERRIT_BRANCH,
        GERRIT_USERNAME,
        GERRIT_PASSWORD,
    )

    copy_static_site()

    try:
        reviewer.run()
    except KeyboardInterrupt:
        copy_static_site()
        sys.exit(1)
