# ktest

Kernel test harness adapted for Lustre.

## Setup

```
systemctl --user enable --now podman.socket
pk setup          # writes ~/.ktestrc with kernel and lustre source paths
pk build          # builds the ktest-runner container (--all for distro images too)
```

## Usage

Run jobs:

```
pk job mainline/ml                      # one job
pk job distro/u24 mainline/ml-llmount   # several
pk job lustre-ci                        # a .group file
```

Results go to `/tmp/ktest-results`. Packages go to `/tmp/ktest-packages`.

`pk job native/native-pkg` packages the UKI of an earlier run again when
nothing it is built from has changed (the ktest-runner image, the kernel,
Lustre and ZFS trees, the day's date in the kernel release), and every native
job reuses its Lustre kernel patch the same way. These results are kept in
`~/.cache/ktest/memo`; delete it to force a rebuild.

Run a command in the container directly:

```
pk run ls -l
pk run whoami
```

## Workbench

```
make workbench
make workbench-install    # package and install under ~/.local
workbench                 # or launch "Workbench" from the app grid
```
