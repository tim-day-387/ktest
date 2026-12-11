# SPDX-License-Identifier: GPL-2.0-only

#
# Copyright (c) 2026, Amazon and/or its affiliates. All rights reserved.
# Use is subject to license terms.
#

#
# Author: Timothy Day <timday@amazon.com>
#

import os
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Optional, Dict, List

import podman

from .utils import (
    put_archive,
    get_archive,
    log_container,
    fetch_container_log,
    get_podman_socket,
    _safe_print,
)

# Serialize container creation to avoid podman user namespace race condition
# when multiple keep-id containers are created concurrently
_create_lock = threading.Lock()

# Timeout for container creation API calls. Needs to absorb the
# first-create chown of the image storage layer under userns=keep-id
# on podman versions without idmapped-mount support (<4.5), which can
# take minutes for multi-GB images.
_CREATE_TIMEOUT = 600


@dataclass
class ValidationError:
    """Represents a validation error with details and remediation steps."""

    check_name: str
    message: str
    remediation: Optional[str] = None
    # Underlying error (e.g. from podman) when the check could not be run
    detail: Optional[str] = None


@dataclass
class ContainerJob:
    """Container job configuration and execution."""

    # Configuration fields (set at creation)
    image: str
    command: List[str]
    working_dir: str
    ktest_out_dir: Optional[str] = None
    tarball_paths: Optional[Dict[str, str]] = None
    sync_kernel: bool = False
    sync_lustre: bool = False
    sync_zfs: bool = False
    sync_llvm: bool = False
    dirs: Optional[Dict[str, str]] = None
    use_tarball_input: bool = False
    ccache_dir: Optional[str] = None
    log_path: Optional[str] = None
    get_ktest_out_archive: bool = False
    mount_ktest_out: bool = False
    mount_ktest_lib: bool = False
    package_dir: Optional[str] = None
    memo_dir: Optional[str] = None
    is_vm_run: bool = False
    no_cleanup: bool = False

    def _execute(self, client, podman_socket=None) -> int:
        """Internal execution logic - runs container and manages lifecycle."""
        ktest_out_host = self.ktest_out_dir if self.ktest_out_dir else "/tmp/ktest-out"
        ccache_dir = self.ccache_dir
        # Bind-mount source for built packages, resolved on the host by podman.
        # On a plain host run, create it here (best effort). Under a shared
        # filesystem pk runs inside the ci-lustre container, where this
        # mkdir would only touch the container's private /tmp -- the real host
        # dir is created during validation -- so failures are ignored.
        package_dir = self.package_dir
        if self.mount_ktest_out:
            try:
                pkg_path = Path(package_dir)
                pkg_path.mkdir(parents=True, exist_ok=True)
                pkg_path.chmod(0o777)
            except OSError:
                pass

        # Build overlay volume list.
        # userns_mode="keep-id" maps host UID to container UID, so files
        # appear with correct ownership without per-mount idmap options.
        overlay_volumes = []

        # Add kernel and lustre as overlay volumes if not using tarballs
        if not self.use_tarball_input and self.dirs:
            if self.sync_kernel:
                overlay_volumes.append(
                    {
                        "source": self.dirs["ktest_kernel_source"],
                        "destination": "/home/ktest/git/linux",
                    }
                )
            if self.sync_lustre:
                overlay_volumes.append(
                    {
                        "source": self.dirs["ktest_lustre_source"],
                        "destination": "/home/ktest/git/lustre-release",
                    }
                )
            if self.sync_zfs and self.dirs.get("ktest_zfs_source"):
                overlay_volumes.append(
                    {
                        "source": self.dirs["ktest_zfs_source"],
                        "destination": "/home/ktest/git/zfs",
                    }
                )
            if self.sync_llvm and self.dirs.get("ktest_llvm_source"):
                overlay_volumes.append(
                    {
                        "source": self.dirs["ktest_llvm_source"],
                        "destination": "/home/ktest/git/llvm-project",
                    }
                )

        mounts = [
            {
                "type": "bind",
                "source": ccache_dir,
                "target": "/tmp/ccache",
                "read_only": False,
            },
        ]

        # VM runs need the host root images as a backing file for qemu.
        # Read-only is fine: qemu's snapshot=on provides per-run COW.
        # Some platforms (e.g. coverity) need host tool tarballs from
        # /var/lib/ktest and request the mount via mount_ktest_lib.
        if self.is_vm_run or self.mount_ktest_lib:
            mounts.append(
                {
                    "type": "bind",
                    "source": "/var/lib/ktest",
                    "target": "/var/lib/ktest",
                    "read_only": True,
                }
            )

        # Mount output directory for direct output file access (RPMs/DEBs)
        # Use /tmp/ktest-output to avoid conflicting with /tmp/ktest-out tarball extraction
        if self.mount_ktest_out:
            mounts.append(
                {
                    "type": "bind",
                    "source": package_dir,
                    "target": "/tmp/ktest-output",
                    "read_only": False,
                }
            )

        # git "freshens" a pack when asked to write an object that is already
        # in it: a utime() on the pack file, which on the overlay copies the
        # whole pack up into the container. The native jobs commit the Lustre
        # patch to the kernel tree, and a kernel checkout holds gigabytes of
        # packs. Read-only, the utime() fails and git writes the object loose.
        if any(
            v["destination"] == "/home/ktest/git/linux" for v in overlay_volumes
        ):
            pack_dir = Path(self.dirs["ktest_kernel_source"]) / ".git/objects/pack"
            if pack_dir.is_dir():
                mounts.append(
                    {
                        "type": "bind",
                        "source": str(pack_dir),
                        "target": "/home/ktest/git/linux/.git/objects/pack",
                        "read_only": True,
                    }
                )

        environment = {}

        # Memoized build results (see qlkbuild). A result is only as good as
        # the image it was built in, so tell the build which one this is.
        if self.memo_dir:
            mounts.append(
                {
                    "type": "bind",
                    "source": self.memo_dir,
                    "target": "/tmp/ktest-memo",
                    "read_only": False,
                }
            )
            environment["KTEST_IMAGE_ID"] = client.images.get(self.image).id

        # The initramfs build (lib/libinitramfs.sh) runs `podman` inside the
        # job container to build and export its container image.  A rootless
        # keep-id container can't nest another rootless podman, so expose the
        # host's podman socket instead and point CONTAINER_HOST at it: podman
        # inside the container transparently goes remote, images build in the
        # host's storage, and the layer cache is shared across jobs.
        socket_url = get_podman_socket(podman_socket)
        if socket_url.startswith("unix://"):
            host_socket = socket_url[len("unix://") :]
            if os.path.exists(host_socket):
                mounts.append(
                    {
                        "type": "bind",
                        "source": host_socket,
                        "target": "/run/podman/podman.sock",
                        "read_only": False,
                    }
                )
                environment["CONTAINER_HOST"] = "unix:///run/podman/podman.sock"

        # Create container (but don't start it yet)
        # Remove auto-remove so we can extract archives after completion
        # Serialize creation to avoid podman keep-id user namespace race,
        # and retry on transient socket errors (e.g. timeout under load).
        # Uses a short-timeout client so we detect deadlocks quickly
        # instead of hanging forever.
        command = self.command
        if (
            self.no_cleanup
            and len(command) == 3
            and command[0] == "bash"
            and command[1] == "-c"
        ):
            command = ["bash", "-c", command[2] + "; sleep infinity"]

        create_kwargs = dict(
            image=self.image,
            command=command,
            stdin_open=False,
            devices=["/dev/kvm", "/dev/net/tun"],
            cap_add=["NET_ADMIN", "NET_RAW", "NET_BIND_SERVICE"],
            sysctls={"net.ipv4.ip_forward": "1"},
            userns_mode="keep-id",
            pids_limit=100000,
            overlay_volumes=overlay_volumes,
            mounts=mounts,
            environment=environment,
            remove=False,
            working_dir=self.working_dir,
            # Keep container output out of journald. Rootless podman logs
            # every container's stdout and its own events through the one
            # user@UID.service, which journald rate-limits as a unit; a
            # burst of failing builds dumping their logs at once then drops
            # lines and container died events, and the journald log driver
            # only ends a follow stream when it sees that died event.
            log_config={"Type": "k8s-file"},
        )
        max_retries = 3
        for attempt in range(max_retries):
            try:
                with _create_lock:
                    with podman.PodmanClient(
                        base_url=socket_url, timeout=_CREATE_TIMEOUT
                    ) as create_client:
                        container = create_client.containers.create(**create_kwargs)
                        container_id = container.id
                break
            except Exception:
                if attempt < max_retries - 1:
                    time.sleep(2**attempt)
                else:
                    raise
        # Look up the container via the caller's client (which has no timeout)
        # so that long-running operations like wait() and logs() work normally
        container = client.containers.get(container_id)

        try:
            # Only sync tarballs if using tarball input mode
            if self.use_tarball_input:
                if (
                    self.sync_kernel
                    and self.tarball_paths
                    and "kernel" in self.tarball_paths
                ):
                    put_archive(
                        container, self.tarball_paths["kernel"], "/home/ktest/git"
                    )
                if self.sync_lustre and self.tarball_paths:
                    put_archive(
                        container, self.tarball_paths["lustre"], "/home/ktest/git"
                    )
                if self.sync_zfs and self.tarball_paths and "zfs" in self.tarball_paths:
                    put_archive(container, self.tarball_paths["zfs"], "/home/ktest/git")

            tarball_path = f"{ktest_out_host}.tar"

            if Path(tarball_path).exists():
                put_archive(container, tarball_path, "/tmp")

            container.start()

            # Stream logs in a background thread so container.wait() always
            # unblocks when the container exits, even if podman's log stream
            # fails to send EOF (a known podman bug on some versions).
            log_thread = threading.Thread(
                target=log_container, args=(self.log_path, container), daemon=True
            )
            log_thread.start()

            return_code = container.wait()

            # Drain any remaining log output (30s is generous; stream should
            # already be at EOF since the container just exited).
            log_thread.join(timeout=30)

            # If the follow stream never ended, the file holds only what
            # arrived so far; replace it with the whole log in one request.
            if log_thread.is_alive() and self.log_path:
                _safe_print(
                    f"log stream for {container.name} did not end; refetching"
                )
                try:
                    fetch_container_log(self.log_path, container)
                except Exception as e:
                    _safe_print(f"refetching log for {container.name} failed: {e}")

            if self.get_ktest_out_archive:
                get_archive(container, tarball_path, "/tmp/ktest-out")

            return return_code

        finally:
            if self.no_cleanup:
                print(f"Skipping container cleanup (--no-cleanup): {container.id}")
            else:
                try:
                    container.stop(timeout=5)
                except:
                    pass
                try:
                    container.remove()
                except:
                    pass

    def run(self, client, podman_socket=None) -> int:
        """Synchronous execution - runs container and returns exit code."""
        return self._execute(client, podman_socket=podman_socket)
