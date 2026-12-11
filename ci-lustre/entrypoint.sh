#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Entrypoint script for CI container
# Starts nginx and the Gerrit CI daemon

set -e

# Set by `pk deploy`, along with PODMAN_SOCKET
: "${HOSTING_MODE:?}" "${PODMAN_SOCKET:?}"

OUTPUT_DIR="/var/www/ci-lustre/upstream-patch-review"

echo "Starting CI container with hosting mode: $HOSTING_MODE"

# Cleanup handler
cleanup() {
    echo "Shutting down services..."
    if [ -n "$NGINX_PID" ] && kill -0 $NGINX_PID 2>/dev/null; then
        kill $NGINX_PID
    fi
    if [ -n "$CI_PID" ] && kill -0 $CI_PID 2>/dev/null; then
        kill $CI_PID
    fi
    exit 0
}

trap cleanup SIGTERM SIGINT

# Fetch Linux and Lustre repositories as ktest user
echo "Fetching repositories..."

su - ktest -c '
# A failed clone must stop the container: the daemon would otherwise test
# every patch against an empty tree and publish the failures.
set -e

# Create git directory
mkdir -p /home/ktest/git

# Clone Linux kernel (version from top-level META)
KVER=$(awk "/^Linux-Maximum:/ {print \$2}" /home/ktest/ktest/META)
echo "Cloning Linux kernel v${KVER}..."
git clone --depth 1 --branch "v${KVER}" https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git /home/ktest/git/linux

# Clone Lustre latest master
echo "Cloning Lustre master branch..."
git clone https://review.whamcloud.com/fs/lustre-release /home/ktest/git/lustre-release

# Clone OpenZFS (version from top-level META). qlkbuild builds it out-of-tree
# (build_zfs_full) and bundles the modules into the UKI, so it
# must be present next to linux/ as ~/git/zfs -- otherwise the ZFS build fails
# hunting for its source (no META).
ZVER=$(awk "/^ZFS-Maximum:/ {print \$2}" /home/ktest/ktest/META)
echo "Cloning OpenZFS zfs-${ZVER}..."
git clone --depth 1 --branch "zfs-${ZVER}" https://github.com/openzfs/zfs.git /home/ktest/git/zfs
'

echo "Repository fetch complete"

# Host podman socket, mounted by `pk deploy` at the same path it has on the
# host so that bind-mount sources pk passes to podman resolve on the host.

# Build a fresh VM root image (must run as root). root_image shells out to the
# podman CLI; point it at the host daemon's socket so podman build/create/export
# run against the host rather than a (nonexistent) in-container daemon.
echo "Building root image with root_image create..."
export CONTAINER_HOST="unix://${PODMAN_SOCKET}"
/home/ktest/ktest/root_image create
echo "Root image build complete"

# Clone GitHub Pages repository if in github-pages mode
if [ "$HOSTING_MODE" = "github-pages" ]; then
    echo "Cloning GitHub Pages repository..."

    # Remove existing directory if it exists
    if [ -d "$OUTPUT_DIR" ]; then
        echo "Removing existing OUTPUT_DIR..."
        rm -rf "$OUTPUT_DIR"
    fi

    # Clone the repository as ktest user
    su - ktest -c "
        # Configure git if credentials are provided
        if [ -n \"\$GITHUB_TOKEN\" ]; then
            git config --global credential.helper store
            echo \"https://\$GITHUB_TOKEN@github.com\" > ~/.git-credentials
        fi

        # Clone the repository
        git clone https://tim-day-387:$GITHUB_TOKEN@github.com/tim-day-387/upstream-patch-review.git $OUTPUT_DIR

        # Configure git user for commits
        cd $OUTPUT_DIR
        git config user.name \"John Ktest\"
        git config user.email \"john@ktest.com\"

	# Clean old reviews
	# Use find rather than a glob: the repository holds enough files
	# that the expanded glob overflows the argument list limit.
	find . -maxdepth 1 -type f '(' -name '*.html' -o -name '*.json' \
		-o -name '*.log' -o -name '*.css' -o -name '*.js' ')' -delete
    "

    echo "GitHub Pages repository cloned successfully"
fi

# Start nginx if in nginx mode
if [ "$HOSTING_MODE" = "nginx" ]; then
    echo "Starting nginx..."
    nginx -g "daemon off;" &
    NGINX_PID=$!
    echo "Nginx started with PID $NGINX_PID"
fi

# Wait a moment for nginx to start
sleep 2

# Fix podman socket permissions for ktest user
if [ -S "$PODMAN_SOCKET" ]; then
    echo "Setting permissions on $PODMAN_SOCKET..."
    chmod 666 "$PODMAN_SOCKET"
else
    echo "Warning: $PODMAN_SOCKET not found"
fi

# Function to start the CI daemon
start_ci_daemon() {
    echo "Starting Gerrit CI daemon..."
    su - ktest -c "cd /home/ktest/ktest/ci-lustre/ && GERRIT_USERNAME='$GERRIT_USERNAME' GERRIT_PASSWORD='$GERRIT_PASSWORD' PODMAN_SOCKET='$PODMAN_SOCKET' HOSTING_MODE='$HOSTING_MODE' python3 gerrit_build-and-test-new.py" &
    CI_PID=$!
    echo "CI daemon started with PID $CI_PID"
}

# Start the CI daemon as a background service
start_ci_daemon

# Monitor and restart CI daemon if it dies
while true; do
    if ! kill -0 $CI_PID 2>/dev/null; then
        echo "CI daemon died, restarting in 5 seconds..."
        sleep 5
        start_ci_daemon
    fi
    sleep 10
done
