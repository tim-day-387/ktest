# SPDX-License-Identifier: GPL-2.0-only

#
# Copyright (c) 2026, Amazon and/or its affiliates. All rights reserved.
# Use is subject to license terms.
#

#
# Author: Timothy Day <timday@amazon.com>
#

import os
import subprocess
import sys
import threading
import time
from pathlib import Path


# Lock for thread-safe printing from worker threads
_print_lock = threading.Lock()


def _safe_print(msg):
    """Thread-safe print that ensures atomic line output."""
    with _print_lock:
        print(msg)


def get_podman_socket(custom_socket=None):
    """Get podman socket URL, preferring custom socket if provided."""
    if custom_socket:
        return custom_socket
    return f"unix:///run/user/{os.getuid()}/podman/podman.sock"


def get_podman_client(podman_socket=None):
    """Create a PodmanClient for long-running operations (no timeout)."""
    import podman

    socket_url = get_podman_socket(podman_socket)
    return podman.PodmanClient(base_url=socket_url)


def put_archive(container, tarball_path, archive_path):
    """Put a tarball archive into a container."""
    start_time = time.time()
    with open(tarball_path, "rb") as f:
        container.put_archive(archive_path, f)
    elapsed = int(time.time() - start_time)
    _safe_print(f"PUT {tarball_path} {elapsed}s")


def get_archive(container, tarball_path, archive_path):
    """Get an archive from a container."""
    archive_start_time = time.time()
    archive_stream, _ = container.get_archive(archive_path)
    with open(tarball_path, "wb") as f:
        for chunk in archive_stream:
            f.write(chunk)
    elapsed = int(time.time() - archive_start_time)
    _safe_print(f"GET {tarball_path} {elapsed}s")


def _fix_log_newlines(log_path):
    # I can't fix this any other way...
    subprocess.run(["sed", "-i", "s/\r\r/\r/g", log_path], check=True)


def log_container(log_path, container):
    """Write container logs to file or stdout."""
    if log_path:
        # Flush every line: this runs in a daemon thread that may still be
        # blocked in the follow stream when the process exits, and anything
        # left in the file buffer at that point is lost.
        with open(log_path, "wb") as log_file:
            for line in container.logs(stream=True, stdout=True, stderr=True):
                log_file.write(line)
                log_file.flush()

        _fix_log_newlines(log_path)
    else:
        for line in container.logs(stream=True, stdout=True, stderr=True):
            print(line.decode("utf-8"), end="")


def fetch_container_log(log_path, container):
    """Overwrite log_path with the container's complete log in one request.

    Used when the follow stream from log_container did not end after the
    container exited, so the file may be short. The streamed bytes are a
    prefix of the full log, so a late write from the stuck thread is
    harmless.
    """
    with open(log_path, "wb") as log_file:
        for frame in container.logs(stream=False, stdout=True, stderr=True):
            log_file.write(frame)

    _fix_log_newlines(log_path)


def get_ccache_dir(shared_filesystem_path=None):
    """Resolve the ccache directory path based on shared filesystem argument.

    Args:
        shared_filesystem_path: Optional path from --shared-filesystem argument

    Returns:
        Path to the ccache directory on the host
    """
    if shared_filesystem_path is None:
        # Default: ~/.cache/ktest/ccache
        ccache_dir = Path.home() / ".cache" / "ktest" / "ccache"
    else:
        # User provided a path - append /ktest/ccache to it
        ccache_dir = Path(shared_filesystem_path) / "ktest" / "ccache"

    return str(ccache_dir.resolve())


def get_memo_dir(shared_filesystem_path=None):
    """Resolve the directory for memoized build results (see qlkbuild).

    Sits next to the ccache directory: both are caches that persist across
    runs and are bind-mounted into job containers.

    Args:
        shared_filesystem_path: Optional path from --shared-filesystem argument

    Returns:
        Path to the memo directory on the host
    """
    return str(Path(get_ccache_dir(shared_filesystem_path)).parent / "memo")


def get_package_dir(shared_filesystem_path=None):
    """Resolve the package output directory (built RPMs/DEBs) based on shared
    filesystem argument.

    Mirrors get_ccache_dir. This path is used as a bind-mount source for job
    containers, which podman resolves on the host. When pk runs inside
    the ci-lustre container, a directory created in the container's private /tmp
    would not exist on the host, so the path must live under the shared
    filesystem and be created on the host (see _validate_package_directory).

    Args:
        shared_filesystem_path: Optional path from --shared-filesystem argument

    Returns:
        Path to the package output directory on the host
    """
    if shared_filesystem_path is None:
        # Default: /tmp/ktest-packages (a host run, where this path is the
        # conventional drop location for built RPMs/DEBs)
        return "/tmp/ktest-packages"

    # User provided a path - append /ktest/packages to it
    return str((Path(shared_filesystem_path) / "ktest" / "packages").resolve())


def is_in_home(path):
    """Check if a path is within the home directory."""
    home = Path.home().resolve()
    try:
        return home in Path(path).resolve().parents or Path(path).resolve() == home
    except FileNotFoundError:
        # resolve() can fail if path doesn't exist
        return False


def create_source_tarballs(dirs, include_kernel=True):
    """Create tarballs for kernel, lustre, and optionally zfs sources in /tmp/.

    Returns dict with paths to the created tarballs.
    """
    tarball_paths = {}

    # The LLVM tree is only synced via overlay mounts: a tarball of a full
    # llvm-project checkout would be several GB per job.
    if dirs.get("ktest_llvm_source"):
        print("Note: custom LLVM is not synced in tarball input mode")

    # Create kernel tarball using git archive (skipped for distro platforms)
    if include_kernel:
        kernel_tarball = "/tmp/ktest-kernel.tar.gz"
        print(f"Creating kernel tarball at {kernel_tarball}...")
        subprocess.run(
            [
                "tar",
                "-czf",
                kernel_tarball,
                "--transform",
                "s,^./,linux/,",
                ".",
            ],
            cwd=dirs["ktest_kernel_source"],
            check=True,
        )
        tarball_paths["kernel"] = kernel_tarball

    # Create lustre tarball using regular tar
    lustre_tarball = "/tmp/ktest-lustre.tar.gz"
    print(f"Creating lustre tarball at {lustre_tarball}...")
    subprocess.run(
        [
            "tar",
            "-czf",
            lustre_tarball,
            "--transform",
            "s,^./,lustre-release/,",
            ".",
        ],
        cwd=dirs["ktest_lustre_source"],
        check=True,
    )
    tarball_paths["lustre"] = lustre_tarball

    # Create ZFS tarball if ZFS source exists
    if dirs.get("ktest_zfs_source") and Path(dirs["ktest_zfs_source"]).exists():
        zfs_tarball = "/tmp/ktest-zfs.tar.gz"
        print(f"Creating ZFS tarball at {zfs_tarball}...")
        subprocess.run(
            [
                "tar",
                "-czf",
                zfs_tarball,
                "--transform",
                "s,^./,zfs/,",
                ".",
            ],
            cwd=dirs["ktest_zfs_source"],
            check=True,
        )
        tarball_paths["zfs"] = zfs_tarball

    return tarball_paths


def load_ktestrc():
    """Load environment variables from ~/.ktestrc if it exists."""
    ktestrc_path = Path.home() / ".ktestrc"
    env_vars = {}

    if ktestrc_path.exists():
        try:
            # Execute the shell script and capture exported variables
            result = os.popen(f"bash -c 'source {ktestrc_path} && env'").read()
            for line in result.strip().split("\n"):
                if "=" in line:
                    key, value = line.split("=", 1)
                    env_vars[key] = value
        except Exception as e:
            print(f"Warning: Failed to load ~/.ktestrc: {e}")

    return env_vars


def get_cwd_lustre_source():
    """Resolve the Lustre source tree containing the current directory.

    Uses the top of the enclosing git checkout, so pk can be run from any
    subdirectory of a Lustre tree, and falls back to the current directory
    itself when it is not in a git checkout.
    """
    cwd = Path.cwd().resolve()
    try:
        result = subprocess.run(
            ["git", "rev-parse", "--show-toplevel"],
            cwd=cwd,
            capture_output=True,
            text=True,
            check=True,
        )
        source = Path(result.stdout.strip()).resolve()
    except (subprocess.CalledProcessError, FileNotFoundError):
        source = cwd

    if not (source / "lustre").is_dir() or not (source / "lnet").is_dir():
        print(f"Error: --lustre-cwd: {source} does not look like a Lustre source tree")
        sys.exit(1)

    return str(source)


def get_ktest_dirs(ktest_dir, lustre_cwd=False):
    """Get ktest directory paths.

    Args:
        ktest_dir: Path to the ktest directory (where pk lives)
        lustre_cwd: Use the Lustre tree containing the current directory
            instead of the one configured in ~/.ktestrc

    Returns:
        Dictionary with ktest_dir, ktest_kernel_source, ktest_lustre_source, ktest_zfs_source
    """
    # Load variables from ~/.ktestrc
    ktestrc_vars = load_ktestrc()

    # Get kernel source from environment, ktestrc, or default location
    ktest_kernel_source = os.environ.get("ktest_kernel_source")
    if not ktest_kernel_source:
        ktest_kernel_source = ktestrc_vars.get("ktest_kernel_source")
    if not ktest_kernel_source:
        linux_path = Path.home() / "git" / "linux"
        if linux_path.exists():
            ktest_kernel_source = str(linux_path.resolve())

    if not ktest_kernel_source or not Path(ktest_kernel_source).exists():
        ktestrc_path = Path.home() / ".ktestrc"
        if not ktestrc_path.exists():
            print("Error: kernel source directory not found")
            print("")
            print("Please run 'pk setup' to configure paths,")
            print("or set the ktest_kernel_source environment variable")
        else:
            print(
                f"Error: kernel source directory {ktest_kernel_source} does not exist"
            )
        sys.exit(1)

    ktest_lustre_source = None
    if lustre_cwd:
        ktest_lustre_source = get_cwd_lustre_source()
    if not ktest_lustre_source:
        ktest_lustre_source = ktestrc_vars.get("ktest_lustre_source")
    if not ktest_lustre_source:
        ktest_lustre_source = str(Path(ktest_kernel_source).parent / "lustre-release")

    # Get ZFS source from environment, ktestrc, or default location
    ktest_zfs_source = os.environ.get("ktest_zfs_source")
    if not ktest_zfs_source:
        ktest_zfs_source = ktestrc_vars.get("ktest_zfs_source")
    if not ktest_zfs_source:
        zfs_path = Path(ktest_kernel_source).parent / "zfs"
        if zfs_path.exists():
            ktest_zfs_source = str(zfs_path.resolve())

    # Get LLVM source from environment, ktestrc, or default location. When
    # present it is overlay-mounted into build containers and qlkbuild builds
    # and uses that toolchain instead of the packaged clang.
    ktest_llvm_source = os.environ.get("ktest_llvm_source")
    if not ktest_llvm_source:
        ktest_llvm_source = ktestrc_vars.get("ktest_llvm_source")
    if not ktest_llvm_source:
        llvm_path = Path(ktest_kernel_source).parent / "llvm-project"
        if llvm_path.exists():
            ktest_llvm_source = str(llvm_path.resolve())

    return {
        "ktest_dir": str(ktest_dir),
        "ktest_kernel_source": ktest_kernel_source,
        "ktest_lustre_source": ktest_lustre_source,
        "ktest_zfs_source": ktest_zfs_source,
        "ktest_llvm_source": ktest_llvm_source,
    }


def get_task_name(job_config, goal):
    """Get the task name for a job."""
    job_name = job_config["name"]
    run_description = job_config.get(goal, "").strip()
    if run_description:
        task_name = f"{job_name} {goal} {run_description}"
    else:
        task_name = f"{job_name} {goal}"

    return task_name


def get_git_hash(repo_path):
    """Get the current git commit hash from a repository.

    Args:
        repo_path: Path to the git repository

    Returns:
        The full git commit hash as a string, or None if not a git repo
    """
    try:
        result = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            cwd=repo_path,
            capture_output=True,
            text=True,
            check=True,
        )
        return result.stdout.strip()
    except subprocess.CalledProcessError:
        return None


def get_git_version_info(repo_path):
    """Get git tag and short commit hash from a repository.

    Args:
        repo_path: Path to the git repository

    Returns:
        Tuple of (tag, short_commit), falling back to "unknown" on failure
    """
    try:
        tag = subprocess.run(
            ["git", "describe", "--tags", "--abbrev=0"],
            cwd=repo_path,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
    except subprocess.CalledProcessError:
        tag = "unknown"

    try:
        commit = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"],
            cwd=repo_path,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
    except subprocess.CalledProcessError:
        commit = "unknown"

    return tag, commit


def get_meta_field(ktest_dir, field):
    """Get a field from the top-level META file.

    Args:
        ktest_dir: Path to the ktest directory (where META lives)
        field: Field name without the trailing colon (e.g. "ZFS-Maximum")

    Returns:
        The field's value with surrounding whitespace stripped

    Raises:
        RuntimeError: if the field cannot be found
    """
    meta_path = Path(ktest_dir) / "META"
    for line in meta_path.read_text().splitlines():
        if line.startswith(f"{field}:"):
            return line.split(":", 1)[1].strip()
    raise RuntimeError(f"{field} not found in {meta_path}")


def get_zfs_version(ktest_dir):
    """Get the ZFS version (ZFS-Maximum) from the top-level META file."""
    return get_meta_field(ktest_dir, "ZFS-Maximum")


def get_nvidia_driver_version(ktest_dir):
    """Get the NVIDIA driver version (NVIDIA-Driver) from the top-level META file.

    This pins both the open-gpu-kernel-modules tag qlkbuild builds against the
    kernel and the .run installer whose userland rides along in the UKI; see
    tools/nvidia-userland-payload.sh.
    """
    return get_meta_field(ktest_dir, "NVIDIA-Driver")


class TeeWriter:
    """Write to multiple streams simultaneously."""

    def __init__(self, *streams):
        self.streams = streams

    def write(self, data):
        for stream in self.streams:
            stream.write(data)
            stream.flush()

    def flush(self):
        for stream in self.streams:
            stream.flush()
