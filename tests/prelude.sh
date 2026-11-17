#!/usr/bin/env bash
# Basic libs for ktest tests:

. $(dirname $(readlink -e "${BASH_SOURCE[0]}"))/../lib/common.sh

if [[ ! -v ktest_interactive ]]; then
    ktest_failfast=false
    ktest_interactive=false
    ktest_verbose=false
    ktest_priority=0
fi

if [[ ! -v ktest_cpus ]]; then
    ktest_cpus=$(nproc)
    ktest_mem=""
    ktest_timeout=""
    ktest_timeout_multiplier=1
    ktest_mem_multiplier=1
    ktest_kernel_append=()
    ktest_kernel_make_append=()

    # virtio-scsi-pci semes to be buggy: reading the superblock on the root
    # filesystem randomly returns zeroes
    #ktest_storage_bus=virtio-scsi-pci
    ktest_storage_bus=virtio-blk
    ktest_images=()

    ktest_scratch_dev=()
    ktest_scratch_dev_sizes=()
    ktest_scratch_dev_count=0

    ktest_make_install=()
    ktest_kernel_config_require=()
    ktest_kernel_config_require_soft=()
    ktest_qemu_append=()
    ktest_compiler="${CC:-gcc}"
    ktest_allow_taint=false
    ktest_lustre_allow_warnings=1

    ktest_tests_unknown=false
    ktest_kconfig_base=
    ktest_no_kbuild=false
    ktest_no_vm=false
    ktest_lustre_root=0
    ktest_networking=
    ktest_host_helper=
    ktest_root_image=
    ktest_uki_firmware=0
    ktest_nvidia=0
    ktest_lustre_userland=0
    ktest_lustre=1
fi

case $ktest_storage_bus in
    virtio-blk)
        ktest_dev_prefix="vd"
        ;;
    *)
        ktest_dev_prefix="sd"
        ;;
esac

require-git()
{
    local req="$1"
    local dir=$(basename $req)
    dir=${dir%%.git}

    if [[ $# -ge 2 ]]; then
	dir=$2
    fi

    dir=$(dirname $(readlink -e "${BASH_SOURCE[1]}"))/$dir

    if [[ ! -d $dir ]]; then
	git clone $req $dir
    fi
}

require-make()
{
    local req=$(dirname $(readlink -e ${BASH_SOURCE[1]}))/$1

    if [[ ! -d $req ]]; then
	echo "require-make: $req not found"
	exit 1
    fi

    ktest_make_install+=("$req")
}

require-kernel-config()
{
    local OLDIFS=$IFS
    IFS=','

    for i in $1; do
	ktest_kernel_config_require+=("$i")
    done

    IFS=$OLDIFS
}

# Drop options from the kernel config requirements, so a test can turn
# off something the shared base config asks for (e.g. DEBUG_FS=n). Takes
# bare option names; a CONFIG_ prefix or =value on the recorded entry is
# ignored when matching.
unrequire-kernel-config()
{
    local keep=()
    local entry opt name

    for entry in "${ktest_kernel_config_require[@]}"; do
	name="${entry%%=*}"
	name="${name#CONFIG_}"

	for opt in "$@"; do
	    [[ $name == "$opt" ]] && continue 2
	done

	keep+=("$entry")
    done

    ktest_kernel_config_require=("${keep[@]}")
}

# Enable CONFIG_EXPERT along with the pile of core options it unhides.
#
# CONFIG_EXPERT gives a Kconfig prompt to a large set of infrastructure
# options that are otherwise invisible and simply default to y (BLOCK,
# SHMEM, PROC_FS, SYSFS, PRINTK, the syscall knobs, ...). new_config()
# builds the base config by running allnoconfig and then marking every
# symbol "is not set"; for invisible options olddefconfig restores their
# default y, but once EXPERT gives them a prompt the "is not set" sticks
# and they stay off. That knocks out huge swaths of the kernel -- e.g.
# BLOCK=n drags SWAP, SCSI, EXT4 and friends down with it, failing the
# config check. Any test that needs EXPERT (PREEMPT_RT depends on it)
# must therefore re-require the defaults EXPERT would otherwise have
# left enabled. This list is the set of default-y options that EXPERT
# unhides on x86_64, derived by diffing the generated config against a
# non-EXPERT build.
require-expert-kernel-config()
{
    require-kernel-config EXPERT

    # Core
    require-kernel-config PRINTK
    require-kernel-config BUG

    # procfs / sysfs / sysctl
    require-kernel-config PROC_FS
    require-kernel-config PROC_SYSCTL
    require-kernel-config PROC_PAGE_MONITOR
    require-kernel-config SYSFS
    require-kernel-config SYSCTL
    require-kernel-config SYSVIPC_SYSCTL

    # Block layer (SWAP/SCSI/EXT4/... hang off this)
    require-kernel-config BLOCK

    # Memory management
    require-kernel-config SHMEM
    require-kernel-config MEMFD_CREATE
    require-kernel-config SECRETMEM
    require-kernel-config VM_EVENT_COUNTERS
    require-kernel-config ZONE_DMA

    # Syscall interfaces
    require-kernel-config FUTEX
    require-kernel-config EPOLL
    require-kernel-config EVENTFD
    require-kernel-config SIGNALFD
    require-kernel-config TIMERFD
    require-kernel-config AIO
    require-kernel-config IO_URING
    require-kernel-config MEMBARRIER
    require-kernel-config RSEQ
    require-kernel-config ADVISE_SYSCALLS
    require-kernel-config CACHESTAT_SYSCALL
    require-kernel-config SGETMASK_SYSCALL
    require-kernel-config POSIX_TIMERS
    require-kernel-config FHANDLE
    require-kernel-config FILE_LOCKING
    require-kernel-config NAMESPACES

    # Core dumps
    require-kernel-config COREDUMP
    require-kernel-config ELF_CORE
    require-kernel-config ALLOW_DEV_COREDUMP

    # TTY / console
    require-kernel-config UNIX98_PTYS
    require-kernel-config VT_CONSOLE
    require-kernel-config VT_CONSOLE_SLEEP
    require-kernel-config VGA_CONSOLE
    require-kernel-config CONSOLE_TRANSLATIONS
    require-kernel-config EARLY_PRINTK

    # Firmware loading
    require-kernel-config FW_LOADER
    require-kernel-config FW_CACHE
    require-kernel-config FIRMWARE_MEMMAP

    # CRC implementations
    require-kernel-config CRC32_ARCH
    require-kernel-config CRC_OPTIMIZATIONS

    # x86 platform bits
    require-kernel-config MODIFY_LDT_SYSCALL
    require-kernel-config X86_16BIT
    require-kernel-config X86_ESPFIX64
    require-kernel-config X86_PAT
    require-kernel-config X86_UMIP
    require-kernel-config MTRR
    require-kernel-config DMI
    require-kernel-config DMI_SCAN_MACHINE_NON_EFI_FALLBACK
    require-kernel-config ARCH_MAY_HAVE_PC_FDC
    require-kernel-config ARCH_USES_PG_ARCH_2
    require-kernel-config ISA_DMA_API
    require-kernel-config GENERIC_ISA_DMA
    require-kernel-config I8253_LOCK
    require-kernel-config PCSPKR_PLATFORM
    require-kernel-config RANDOMIZE_KSTACK_OFFSET
}

require-kernel-config-soft()
{
    ktest_kernel_config_require_soft+=("$1")
}

require-qemu-append()
{
    ktest_qemu_append+=("$@")
}

require-qemu-prepend()
{
    ktest_qemu_prepend+=("$@")
}

require-kernel-append()
{
    ktest_kernel_append+=("$1")
}

require-kernel-make-append()
{
    ktest_kernel_make_append+=("$1")
}

require-gcov()
{
    local dir=$(echo "${1%/}"|tr / _)

    require-kernel-make-append "GCOV_PROFILE_$dir=y"
    require-kernel-config GCOV_KERNEL
}

config-scratch-devs()
{
    local chars=( {b..z} )

    ktest_scratch_dev+=("/dev/${ktest_dev_prefix}${chars[$ktest_scratch_dev_count]}")
    ktest_scratch_dev_count=$((ktest_scratch_dev_count + 1))

    ktest_scratch_dev_sizes+=("$1")
}

config-image()
{
    ktest_images+=("$1")
}

config-cpus()
{
    ktest_cpus=$1
}

config-mem()
{
    local bytes=$(echo $1|numfmt --from=iec)
    ktest_mem=$((bytes / 1048576))
}

config-mem-multiplier()
{
    ktest_mem_multiplier=$(($ktest_mem_multiplier * $1))
}

config-timeout()
{
    n=$1
    if [ "${EXTENDED_DEBUG:-0}" == 1 ]; then
	n=$((n * 2))
    fi
    ktest_timeout=$n
}

config-timeout-multiplier()
{
    ktest_timeout_multiplier=$(($ktest_timeout_multiplier * $1))
}

config-compiler()
{
    ktest_compiler=$1
}

config-kernel-base()
{
    ktest_kconfig_base=$1
}

config-lustre-root()
{
    ktest_lustre_root=1
    ktest_root_image="/var/lib/ktest/lustre_root.amd64"
}

config-networking()
{
    ktest_networking=$1
}

# Run a program on the host for as long as the VM is up, e.g. a network peer
# for the test.  Both it and the test get $ktest_helper_dir, a host directory
# (seen through /host in the VM) for the two sides to exchange files through.
# A relative path is relative to the test.
config-host-helper()
{
    local helper=$1

    [[ $helper = /* ]] || helper="$(dirname "$(readlink -e "$0")")/$helper"
    ktest_host_helper=$helper
}

config-no-kbuild()
{
    ktest_no_kbuild=true
}

config-no-vm()
{
    ktest_no_vm=true
}

config-uki-firmware()
{
    ktest_uki_firmware=1
}

# Build the NVIDIA open-gpu-kernel-modules out-of-tree against the kernel under
# test and bundle the resulting modules, plus the matching driver userland,
# into the initramfs.  See build_nvidia in qlkbuild.  The driver owns the GPU
# instead of nouveau, so a test opting into this should disable DRM_NOUVEAU.
#
# /init delivers the userland by loop-mounting a squashfs and overlaying
# it onto the root before switch_root (overlay_nvidia_userland in init/init);
# requiring them built in keeps that mount independent of module loading.
config-nvidia-modules()
{
    ktest_nvidia=1
    require-kernel-config BLK_DEV_LOOP=y,SQUASHFS=y,SQUASHFS_ZSTD=y,OVERLAY_FS=y
}

# Build the Lustre utilities shared and ship them, with the test suite and the
# ZFS libraries they link, to the VM (stage_lustre_userland in qlkbuild).  For
# tests of the userland itself; the default is the root image's own.
config-lustre-userland()
{
    ktest_lustre_userland=1
}

# Skip building Lustre (and applying its kernel patch) for tests that only need
# the kernel itself - e.g. plain in-tree filesystem tests.  See cmd_build in
# qlkbuild.
config-no-lustre()
{
    ktest_lustre=0
}

allow_taint()
{
    ktest_allow_taint=true
}

create_ktest_user()
{
    groupadd -g 1000 ktest_group	>& /dev/null || true
    useradd -u 1000 -g 1000 ktest_user	>& /dev/null || true
}

set_watchdog()
{
    ktest_timeout=$1
    ktest_timeout=$((ktest_timeout * ktest_timeout_multiplier))

    echo WATCHDOG $ktest_timeout
}

check_dmesg()
{
    ! dmesg |
	awk '/========= TEST/{last=NR} {if(NR>last && last!=0) print}'|
	grep -E -q -e "kernel BUG at" \
	    -e "WARNING:" \
	    -e "\bBUG:" \
	    -e "Oops:" \
	    -e "possible recursive locking detected" \
	    -e "Internal error" \
	    -e "(INFO|ERR): suspicious RCU usage" \
	    -e "INFO: possible circular locking dependency detected" \
	    -e "general protection fault:" \
	    -e "BUG .* remaining" \
	    -e "UBSAN:"
}

ktest_in_vm()
{
    [[ -e /dev/kmsg ]] && [[ -w /dev/kmsg ]]
}

to_kmsg()
{
    if ktest_in_vm; then
	cat > /dev/kmsg
    else
	cat
    fi
}

run_test()
{
    local test_file=$(basename -s .ktest $0)
    local test_name=$1
    local test_fn=test_$test_name
    local out_base=${ktest_out:-/ktest-out}
    local test_output=$out_base/out/$test_file.$test_name

    if [[ $(type -t $test_fn) != function ]]; then
	echo "test $test_name does not exist"
	exit 1
    fi

    mkdir -p $test_output

    if ktest_in_vm; then
	echo "|/bin/cp --sparse=always /dev/stdin $test_output/core.%e.PID%p.SIG%s.TIME%t" > /proc/sys/kernel/core_pattern
    fi

    $test_fn

    if ktest_in_vm; then
	check_dmesg
	dmesg -C
    fi
}

run_tests()
{
    local tests_passed=()
    local tests_failed=()

    echo
    echo "Running tests $@"
    echo

    for i in $@; do
	echo "========= TEST   $i" | to_kmsg

	local start=$(date '+%s')
	local ret=0
	(set -e; run_test $i)
	ret=$?
	local finish=$(date '+%s')

	pkill -P $$ >/dev/null || true

	echo

	if [[ $ret = 0 ]]; then
	    echo "========= PASSED $i in $(($finish - $start))s" | to_kmsg
	    tests_passed+=($i)
	else
	    echo "========= FAILED $i in $(($finish - $start))s" | to_kmsg
	    tests_failed+=($i)

	    # Try to clean up after a failed test so we can run the rest of
	    # the tests - unless failfast is enabled, or there was only one
	    # test to run:

	    $ktest_failfast  && break
	    [[ $# = 1 ]] && break

	    awk '{print $2}' /proc/mounts | grep ^/mnt | sort -r 2>/dev/null | while read -r mnt; do
		while [[ -n $(fuser -k -M -m $mnt) ]]; do
		    sleep 1
		done
		umount $mnt
	    done
	fi
    done

    echo
    echo "Passed: ${tests_passed[@]}"
    echo "Failed: ${tests_failed[@]}"

    return ${#tests_failed[@]}
}

list_tests()
{
    declare -F|sed -ne '/ test_/ s/.*test_// p'
}

# must have at least one init function to avoid errors below:
init_noop()
{
    true
}

run_init_hooks()
{
    for h in `declare -F|grep -Eo '\<init_.*'`; do
	echo "hook $h"
	$h
    done
}

main()
{
    if [[ $# = 0 ]]; then
	exit 0
    fi

    local arg=$1
    shift

    case $arg in
	deps)
	    echo "ktest_arch=$ktest_arch"
	    echo "ktest_compiler=$ktest_compiler"
	    echo "ktest_cpus=$ktest_cpus"
	    echo "ktest_mem=$((ktest_mem * ktest_mem_multiplier))"
	    echo "ktest_timeout=$((ktest_timeout * ktest_timeout_multiplier))"
	    echo "ktest_kernel_append=(${ktest_kernel_append[@]})"
	    echo "ktest_kernel_make_append=(${ktest_kernel_make_append[@]})"
	    echo "ktest_storage_bus=$ktest_storage_bus"
	    echo "ktest_images=(${ktest_images[@]})"
	    echo "ktest_scratch_dev_sizes=(${ktest_scratch_dev_sizes[@]})"
	    echo "ktest_make_install=(${ktest_make_install[@]})"
	    echo "ktest_kernel_config_require=(${ktest_kernel_config_require[@]})"
	    echo "ktest_kernel_config_require_soft=(${ktest_kernel_config_require_soft[@]})"
	    echo "ktest_qemu_append=(${ktest_qemu_append[@]})"
	    echo "ktest_qemu_prepend=(${ktest_qemu_prepend[@]})"
	    echo "ktest_allow_taint=$ktest_allow_taint"
	    echo "ktest_tests_unknown=$ktest_tests_unknown"
	    echo "ktest_kconfig_base=$ktest_kconfig_base"
	    echo "ktest_no_kbuild=$ktest_no_kbuild"
	    echo "ktest_no_vm=$ktest_no_vm"
	    echo "ktest_lustre_allow_warnings=$ktest_lustre_allow_warnings"
	    echo "ktest_lustre_root=$ktest_lustre_root"
	    echo "ktest_uki_firmware=$ktest_uki_firmware"
	    echo "ktest_nvidia=$ktest_nvidia"
	    echo "ktest_lustre_userland=$ktest_lustre_userland"
	    echo "ktest_lustre=$ktest_lustre"
	    if [[ -n $ktest_networking ]]; then
		echo "ktest_networking=$ktest_networking"
	    fi
	    if [[ -n $ktest_host_helper ]]; then
		echo "ktest_host_helper=$ktest_host_helper"
	    fi
	    if [[ -n $ktest_root_image ]]; then
		echo "ktest_root_image=$ktest_root_image"
	    fi
	    ;;
	init)
	    create_ktest_user
	    run_init_hooks
	    ;;
	list-tests)
	    list_tests
	    ;;
	run-tests)
	    run_tests "$@"
	    ;;
	*)
	    usage
	    exit 1
	    ;;
    esac
}
