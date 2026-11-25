# SPDX-License-Identifier: GPL-2.0-only

#
# Copyright (c) 2026, Amazon and/or its affiliates. All rights reserved.
# Use is subject to license terms.
#

#
# Author: Timothy Day <timday@amazon.com>
#

from ..models import ContainerJob
from ..utils import get_podman_client, get_ccache_dir


def cmd_run(args, podman_socket=None, shared_filesystem=None):
    """Run a command in a ktest container (no source trees are mounted)."""
    # Resolve ccache directory
    ccache_dir = get_ccache_dir(shared_filesystem)

    with get_podman_client(podman_socket) as client:
        job = ContainerJob(
            image="ktest-runner:latest",
            command=args.command,
            working_dir="/home/ktest/ktest",
            ccache_dir=ccache_dir,
        )
        return job.run(client, podman_socket=podman_socket)
