#!/bin/usr/env bash

. "$ktest_dir/lib/util.sh"
. "$ktest_dir/lib/parse-test.sh"
. "$ktest_dir/lib/libinitramfs.sh"

if [[ $(id -u) = 0 ]] ; then
    echo $0 should not be run as root
    exit 1
fi

ktest_root_image=""	# virtual machine root filesystem
                        #       defaults: /var/lib/ktest/root
                        #       auto-override: $HOME/.ktest/root
ktest_kernel_source="."	# dir of kernel source
			#       defaults: current directory
ktest_out="./ktest-out"	# dir for test output (logs, code coverage, etc.)

ktest_priority=0	# hint for how long test should run
ktest_interactive=false	# if set to true, timeout is ignored completely
                        #       sets with: -I
ktest_failfast=false
ktest_loop=false
ktest_verbose=false	# if false, append quiet to kernel commad line
ktest_kgdb=false
ktest_ssh_port=0
ktest_networking=user
ktest_host_helper=""	# program to run on the host while the VM is up
ktest_nice=0
ktest_no_kbuild=false
ktest_no_vm=false

# Lustre root filesystem support
ktest_lustre_root=0		# if true, boot from Lustre root filesystem

checkdep socat
checkdep brotli

# config files:
[[ -f $HOME/.ktestrc ]]		&& . "$HOME/.ktestrc"

# args:

ktest_args="p:IFLvxn:N:"
parse_ktest_arg()
{
    local arg=$1

    case $arg in
	p)
	    ktest_priority=$OPTARG
	    ;;
	I)
	    ktest_interactive=true
	    ;;
	F)
	    ktest_failfast=true
	    ;;
	L)
	    ktest_loop=true
	    ;;
	v)
	    ktest_verbose=true
	    ;;
	x)
	    set -x
	    ;;
	n)
	    ktest_networking=$OPTARG
	    ;;
	N)
	    ktest_nice=$OPTARG
	    ;;
    esac
}

parse_args_post()
{
    parse_arch "$ktest_arch"

    ktest_out=$(readlink -f "$ktest_out")
    ktest_kernel_binary="$ktest_out/kernel.$ktest_arch"

    if $ktest_interactive; then
	ktest_kgdb=true
    fi

    if [[ $ktest_nice != 0 ]]; then
	renice  --priority $ktest_nice $$ >/dev/null
    fi
}

# subcommands:

ktest_run()
{
    if [[ $# = 0 ]]; then
	echo "$0: missing test"
	exit 1
    fi

    ktest_test=$1
    shift
    ktest_testargs="$@"

    parse_test_deps "$ktest_test"

    start_vm
}

ktest_boot()
{
    ktest_interactive=true
    ktest_kgdb=true

    ktest_run "$ktest_dir/tests/fs/lustre/boot.ktest" "$@"
}

ktest_ssh()
{
    local ssh_cmd=(ssh -t -F /dev/null					\
	    -o CheckHostIP=no						\
	    -o StrictHostKeyChecking=no					\
	    -o UserKnownHostsFile=/dev/null				\
	    -o NoHostAuthenticationForLocalhost=yes			\
	    -o ServerAliveInterval=2					\
	    -o ControlMaster=no						\
	    -o IdentitiesOnly=yes					\
	)

    if [[ -f $ktest_out/vm/ssh_port ]]; then
	ktest_ssh_port=$(<$ktest_out/vm/ssh_port)
	ssh_cmd+=(-p $ktest_ssh_port)
    else
	echo "No networking found"
	exit 1
    fi

    exec "${ssh_cmd[@]}" root@localhost "$@"
}

ktest_gdb()
{
    exec gdb -ex "set remote interrupt-on-connect"			\
	     -ex "target remote | socat UNIX-CONNECT:$ktest_out/vm/gdb -"\
	     "$ktest_kernel_binary/vmlinux"
}

ktest_kgdb()
{
    ktest_sysrq g

    exec gdb -ex "set remote interrupt-on-connect"			\
	     -ex "target remote | socat UNIX-CONNECT:$ktest_out/vm/kgdb -"\
	     "$ktest_kernel_binary/vmlinux"
}

ktest_mon()
{
    exec socat UNIX-CONNECT:"$ktest_out/vm/mon" STDIO
}

ktest_sysrq()
{
    local key=$1

    echo sendkey alt-sysrq-$key | socat - "UNIX-CONNECT:$ktest_out/vm/mon"
}

save_env()
{
    set |grep -v "^PATH=" > "$ktest_out/vm/env_tmp"
    readonly_variables="$(readonly | cut -d= -f1 | cut -d' ' -f3)"
    for variable in ${readonly_variables}
    do
	grep -v "${variable}" "$ktest_out/vm/env_tmp" > "$ktest_out/vm/env"
	cp "$ktest_out/vm/env" "$ktest_out/vm/env_tmp"
    done
    sed -i "s/^ ;$//g" "$ktest_out/vm/env"
    rm -rf "$ktest_out/vm/env_tmp"
}

get_unused_port()
{
    # This probably shouldn't be needed, but I was unable to determine which
    # part of the pipeline was returning an error:
    set +o pipefail
    comm -23 --nocheck-order \
	<(seq 10000 65535) \
	<(ss -tan | awk '{print $4}' | cut -d':' -f2 | grep '[0-9]\{1,5\}' | sort -n | uniq) \
	| shuf | head -n1
}

start_vm()
{
    log_verbose "ktest_arch=$ktest_arch"

    checkdep $QEMU_BIN $QEMU_PACKAGE
    check_root_image_exists

    if [[ ! -f $ktest_root_image ]]; then
	echo "VM root filesystem $ktest_root_image not found"
	exit 1
    fi

    # upper case vars aren't exported to vm:
    local home=$HOME

    get_tmpdir

    rm -f "$ktest_out/core.*"
    rm -f "$ktest_out/vm"
    ln -s "$ktest_tmp" "$ktest_out/vm"

    local kernelargs=()

    # Set up root filesystem kernel arguments
    if [[ $ktest_lustre_root == 1 ]]; then
	# Lustre root filesystem - boot from Lustre mounted via loopback
	kernelargs+=(root=/dev/lustre rw log_buf_len=8M)
	kernelargs+=("lustreroot=lustre_pool,fsname=lustre")
    else
	# Standard block device root filesystem
	kernelargs+=(root=/dev/vda rw log_buf_len=8M)
    fi
    kernelargs+=(mitigations=off)
    # Boot straight through the initramfs shell: /init sees ktest.bootnow and
    # runs the boot without spawning a shell (see init/init).
    kernelargs+=(ktest.bootnow)
    kernelargs+=("ktest.dir=$ktest_dir")
    kernelargs+=(ktest.env=$(readlink -f "$ktest_out/vm/env"))
    $ktest_kgdb		&& kernelargs+=(kgdboc=ttyS1,115200 nokaslr)
    $ktest_verbose	|| kernelargs+=(quiet systemd.show_status=0 systemd.log-target=null)

    kernelargs+=(earlycon=uart8250,io,0x3f8,115200n8)

    kernelargs+=("${ktest_kernel_append[@]}")

    local qemu_cmd=("$QEMU_BIN" -nodefaults -nographic)
    qemu_cmd+=(-cpu host -machine type=q35,accel=kvm,nvdimm=on,mem-merge=on)

    local maxmem=$(awk '/MemTotal/ {printf "%dG\n", $2/1024/1024}' /proc/meminfo 2>/dev/null) || maxmem="1T"

    qemu_cmd+=(								\
	-m		"$ktest_mem,slots=8,maxmem=$maxmem"		\
	-smp		"$ktest_cpus"					\
	-device		virtio-serial					\
	-chardev	stdio,mux=on,id=console				\
	-device		virtconsole,chardev=console			\
	-serial		chardev:console					\
	-serial		"unix:$ktest_out/vm/kgdb,server,nowait"		\
	-monitor	"unix:$ktest_out/vm/mon,server,nowait"		\
	-gdb		"unix:$ktest_out/vm/gdb,server,nowait"		\
	-device		virtio-rng-pci					\
	-virtfs		local,path=/,mount_tag=host,security_model=none,multidevs=remap	\
    )

    if [[ ! -f $ktest_kernel_binary/uki.efi ]]; then
	echo "UKI not found at $ktest_kernel_binary/uki.efi (build the kernel first)"
	exit 1
    fi

    local ovmf_code ovmf_vars
    for c in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/edk2-ovmf/OVMF_CODE.fd; do
	[[ -f $c ]] && ovmf_code=$c && break
    done
    for v in /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/OVMF/OVMF_VARS.fd /usr/share/edk2-ovmf/OVMF_VARS.fd; do
	[[ -f $v ]] && ovmf_vars=$v && break
    done

    if [[ -z ${ovmf_code:-} || -z ${ovmf_vars:-} ]]; then
	echo "OVMF firmware not found (install ovmf)"
	exit 1
    fi

    # Per-VM writable copy of UEFI variables
    local vars_copy="$ktest_out/vm/OVMF_VARS.fd"
    install -m0644 "$ovmf_vars" "$vars_copy"

    # QEMU's -smbios uses comma as the option separator; embedded
    # commas in the cmdline (earlycon=uart8250,io,..., kgdboc=ttyS1,
    # 115200, lustreroot=pool,device=...) must be doubled.
    local cmdline_extra=$(join_by " " ${kernelargs[@]})
    cmdline_extra=${cmdline_extra//,/,,}

    qemu_cmd+=(								\
	-drive	if=pflash,format=raw,readonly=on,file="$ovmf_code"	\
	-drive	if=pflash,format=raw,file="$vars_copy"			\
	-kernel	"$ktest_kernel_binary/uki.efi"				\
	-smbios	"type=11,value=io.systemd.stub.kernel-cmdline-extra=$cmdline_extra" \
    )

    case $ktest_networking in
	user)
	    ktest_ssh_port=$(get_unused_port)
	    echo $ktest_ssh_port > "$ktest_out/vm/ssh_port"

	    qemu_cmd+=( \
		-nic    user,model=virtio,hostfwd=tcp:127.0.0.1:$ktest_ssh_port-:22	\
	    )
	    ;;
	tap)
	    local bridge="ktest0"
	    local tap="ktest-tap$$"
	    local bridge_ip="172.20.0.1"
	    local bridge_net="172.20.0.0/24"

	    # Create bridge + NAT if not already set up
	    if ! ip link show "$bridge" &>/dev/null; then
		ip link add "$bridge" type bridge
		ip link set "$bridge" type bridge stp_state 0 forward_delay 0
		ip addr add "$bridge_ip/24" dev "$bridge"
		ip link set "$bridge" up

		iptables -t nat -C POSTROUTING -s "$bridge_net" ! -o "$bridge" -j MASQUERADE 2>/dev/null || \
		    iptables -t nat -A POSTROUTING -s "$bridge_net" ! -o "$bridge" -j MASQUERADE
		iptables -C FORWARD -i "$bridge" -j ACCEPT 2>/dev/null || \
		    iptables -A FORWARD -i "$bridge" -j ACCEPT
		iptables -C FORWARD -o "$bridge" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
		    iptables -A FORWARD -o "$bridge" -m state --state RELATED,ESTABLISHED -j ACCEPT

		# dnsmasq provides DHCP + DNS on the bridge
		dnsmasq \
		    --interface="$bridge"			\
		    --bind-interfaces				\
		    --dhcp-range=172.20.0.10,172.20.0.254,1h	\
		    --dhcp-option=6,"$bridge_ip"		\
		    --dhcp-leasefile=/tmp/ktest-dnsmasq.leases	\
		    --pid-file=/tmp/ktest-dnsmasq.pid		\
		    --log-facility=/tmp/ktest-dnsmasq.log
	    fi

	    # Create TAP device for this VM
	    ip tuntap add dev "$tap" mode tap user $(id -u)
	    ip link set "$tap" master "$bridge"
	    ip link set "$tap" up

	    trap "ip link del $tap 2>/dev/null" EXIT

	    qemu_cmd+=( \
		-netdev	tap,id=net0,ifname="$tap",script=no,downscript=no	\
		-device	virtio-net-pci,netdev=net0				\
	    )
	    ;;
	*)
	    echo "Invalid networking type $ktest_networking"
	    exit 1
    esac

    local disknr=0

    qemu_disk()
    {
	qemu_cmd+=(-drive if=none,format=raw,id=disk$disknr,"$1")
	qemu_cmd+=(-device virtio-blk-pci,drive=disk$disknr)
	disknr=$((disknr + 1))
    }

    qemu_disk file="$ktest_root_image",snapshot=on

    for file in "${ktest_images[@]}"; do
	qemu_disk file="$file",snapshot=on,cache.no-flush=on,cache.direct=off
    done

    for size in "${ktest_scratch_dev_sizes[@]}"; do
	local file="$ktest_out/vm/dev-$disknr"

	truncate -s "$size" "$file"

	qemu_disk file="$file",cache=unsafe
    done

    [ "$(ulimit)" == "unlimited" ] || ulimit -n 65535
    qemu_cmd+=("${ktest_qemu_append[@]}")
    qemu_cmd=("${ktest_qemu_prepend[@]}" "${qemu_cmd[@]}")

    # The host side of a test (config-host-helper): it lives as long as the
    # VM and talks to the test through $ktest_helper_dir
    local helper_pid=
    ktest_helper_dir="$ktest_tmp/helper"

    set +o errexit
    save_env

    if [[ -n $ktest_host_helper ]]; then
	mkdir -p "$ktest_helper_dir"
	ktest_dir="$ktest_dir" ktest_helper_dir="$ktest_helper_dir"	\
	    "$ktest_host_helper" &
	helper_pid=$!
    fi

    stop_host_helper()
    {
	[[ -z $helper_pid ]] && return
	pkill -P "$helper_pid" 2>/dev/null || true
	kill "$helper_pid" 2>/dev/null || true
	wait "$helper_pid" 2>/dev/null || true
    }

    if $ktest_interactive; then
	"${qemu_cmd[@]}"
	stop_host_helper
	return
    fi

    # Non-interactive runs go through lib/supervisor, which enforces
    # $ktest_timeout (refreshed by WATCHDOG lines from the VM), splits out
    # per-test logs, and kills the VM as soon as it reports TEST
    # SUCCESS/FAILED - so a wedged VM can't hang the run forever.  The
    # supervisor's exit status reflects the test result.
    local test_basename=$(basename -s .ktest "$ktest_test")
    local test_logdir="$ktest_out/out"
    local t

    mkdir -p "$test_logdir"

    for t in $ktest_tests; do
	local tdir="$test_logdir/$test_basename.$(echo "$t" | tr / .)"
	mkdir -p "$tdir"
	echo "========= NOT STARTED" > "$tdir/status"
    done

    "$ktest_dir/lib/supervisor"				\
	-S -F						\
	-T "$ktest_timeout"				\
	-b "$test_basename"				\
	-o "$test_logdir"				\
	-f "$test_basename.$(date -Iseconds).log"	\
	-- "${qemu_cmd[@]}"
    local ret=$?

    stop_host_helper
    return $ret
}

map_clang_version() {
    case "$ktest_compiler" in
        clang) echo "1" ;;
        clang-[0-9]*) echo "-${ktest_compiler#clang-}" ;;
        # Custom toolchain: kbuild takes the bin directory (trailing slash
        # required) and prefixes every tool with it, e.g. LLVM=/foo/bin/
        */clang) echo "${ktest_compiler%clang}" ;;
        *) echo "" ;;
    esac
}

do_make()
{
    make --jobs="$ktest_njobs"			\
	--directory="$ktest_kernel_source"    	\
	CC="ccache $ktest_compiler"		\
	LLVM="$(map_clang_version)"		\
	O="$ktest_kernel_build"			\
	INSTALL_MOD_PATH="$ktest_kernel_binary"	\
	KBUILD_MODPOST_WARN=1  	\
	"${ktest_kernel_make_append[@]}"	\
	"${MAKEARGS[@]}"			\
	"$@"
}

new_config()
{
    local kconfig="$ktest_kernel_build/.config"
    if [[ ! -f $kconfig ]]; then
	do_make allnoconfig

	# Really undefine everything:
	sed -i -e 's/\(CONFIG_.*\)=.*/# \1 is not set/' "$kconfig"
    fi
}

kernel_opt()
{
    local cmd=$1
    local opt=$2
    local kconfig="$ktest_kernel_build/.config"
    local config_tool="$ktest_kernel_source/scripts/config"
    local val=y
    local ret=0

    if [[ $opt =~ = ]]; then
	local val=${opt#*=}
	opt="${opt%=*}"
    fi

    case $cmd in
	set)
	    # String symbols must be written quoted (--set-str); --set-val
	    # writes the value bare, which is invalid for a string config and
	    # gets silently reverted to its default by olddefconfig. Tristate
	    # (y/m/n) and int/hex values use --set-val.
	    if [[ $val =~ ^(y|m|n)$ || $val =~ ^-?[0-9]+$ || $val =~ ^0x[0-9a-fA-F]+$ ]]; then
		"$config_tool" --file "$kconfig" --set-val "$opt" "$val"
	    else
		"$config_tool" --file "$kconfig" --set-str "$opt" "$val"
	    fi
	    ;;
	check)
	    local c=$("$config_tool" --file "$kconfig" -s "$opt")

	    [[ $c = undef ]] && c=n

	    if [[ $c != $val ]]; then
		echo "Kernel config option $opt is $c; should be $val"

		# If the current kernel doesn't have the option available,
		# don't fail
		if [[ $(cd $ktest_kernel_source; git grep "CONFIG_$opt") ]]; then
		    ret=1
		fi
	    fi
	    ;;
    esac

    if [[ $ret != 0 ]]; then
	return $ret
    fi
}

# The make variables every kernel build step after the configuration needs.
# Setting them again changes nothing, so each step may: the steps run in
# subshells (run_quiet_with_status), which don't see each other's variables.
kernel_makeargs()
{
    local arg

    for arg in "${MAKEARGS[@]}"; do
	[[ $arg == LOCALVERSION=* ]] && return
    done

    MAKEARGS+=("LOCALVERSION=${KTEST_LOCALVERSION:--ktest}")

    # The in-tree cmd_zstd rules invoke $(ZSTD) single-threaded; at -22 --ultra
    # the vmlinuz compression step is serial and visible in wall time. -T0
    # spawns one worker per core.
    MAKEARGS+=("ZSTD=zstd -T0")
}

configure_kernel()
{
    local kconfig="$ktest_kernel_build/.config"

    if [[ -n $ktest_kconfig_base ]]; then
	cp "$ktest_kconfig_base" "$kconfig"
    else
	new_config
    fi

    log_verbose "kernel_config_require: ${ktest_kernel_config_require[@]}  ${ktest_kernel_config_require_soft[@]}"

    kernel_makeargs

    # EFI stub + initramfs support are required for the UKI boot path.
    # RD_ZSTD: mk-initramfs packs cpio with zstd.
    # KERNEL_ZSTD: compress vmlinuz with zstd — much faster than gzip/xz at
    # similar ratios, dominates build wall time on lustre CI.
    ktest_kernel_config_require+=(EFI EFI_STUB BLK_DEV_INITRD RD_ZSTD KERNEL_ZSTD)

    for opt in "${ktest_kernel_config_require[@]}"; do
	[[ -n $opt ]] && kernel_opt set "$opt"
    done

    for opt in "${ktest_kernel_config_require_soft[@]}"; do
	[[ -n $opt ]] && kernel_opt set "$opt"
    done

    do_make olddefconfig

    for opt in "${ktest_kernel_config_require[@]}"; do
	[[ -n $opt ]] && kernel_opt check "$opt"
    done
}

# What says whether the kernel image and the symbol versions external modules
# are built against are still the ones build_kernel_image left.
kernel_image_state()
{
    stat -c '%n %Y %s' "$ktest_kernel_build/vmlinux"	\
	"$ktest_kernel_build/Module.symvers"
}

# The kernel build comes in two steps so that a caller can do other work next
# to the second one (see build_native in qlkbuild); build_kernel runs both.
#
# build_kernel_image builds what an external module is built against: vmlinux,
# every object of every module, and Module.symvers.  Not the final link of
# the modules, and not the bzImage.
build_kernel_image()
{
    rm -rf "$ktest_kernel_binary"
    mkdir -p "$ktest_kernel_binary"

    if declare -f apply_linux_patches >/dev/null; then
	apply_linux_patches
    fi

    configure_kernel

    echo "compiler: $("$ktest_compiler" --version | head -n1)"

    do_make -k KCFLAGS="-Werror=thread-safety" KBUILD_MODPOST_NOFINAL=1 vmlinux modules

    install -m0644 "$ktest_kernel_build/vmlinux" "$ktest_kernel_binary/vmlinux"
    install -m0644 "$ktest_kernel_build/.config" "$ktest_kernel_binary/config"

    kernel_image_state > "$ktest_kernel_build/.ktest-image-state"
}

# build_kernel_modules builds the rest - the modules' final link (.mod.o, .ko,
# BTF) and the bzImage - and installs the modules.  The make is the plain one
# of the whole kernel: build_kernel_image left nothing else out of date.  If
# this did build vmlinux or Module.symvers again, anything built against them
# in the meantime can't be trusted.
build_kernel_modules()
{
    kernel_makeargs

    do_make -k KCFLAGS="-Werror=thread-safety"

    if [[ "$(kernel_image_state)" != "$(< "$ktest_kernel_build/.ktest-image-state")" ]]; then
	echo "The kernel image was built again while linking the modules"
	exit 1
    fi

    local BOOT=$ktest_kernel_build/arch/$KERNEL_ARCH/boot

    install -m0644 "$BOOT/bzImage"	"$ktest_kernel_binary/vmlinuz"

    # if there weren't actually any modules selected, make modules_install gets
    # confused:
    touch "$ktest_kernel_build/modules.order"
    touch "$ktest_kernel_build/modules.builtin"

    # INSTALL_MOD_STRIP=1 runs `strip --strip-debug` on each installed module.
    # With CONFIG_DEBUG_INFO=y the DWARF sections dominate module size (e.g.
    # i915.ko 131M -> 11M, nouveau.ko 186M -> ~15M), bloating the initramfs and
    # the UKI to the point GRUB runs out of memory loading it.  Stripping only
    # removes debug info; the symbol table and .BTF are preserved, so module
    # loading and BTF-based tooling still work.
    do_make INSTALL_MOD_STRIP=1 modules_install

    local kernel_version=$(cat "$ktest_kernel_build/include/config/kernel.release")
    $DEPMOD -b "$ktest_kernel_binary/" -v $kernel_version
}

build_kernel()
{
    build_kernel_image
    build_kernel_modules
}

build_uki()
{
    local uki_arch=x64

    if ! find_command ukify; then
	echo "ukify not found (install systemd-ukify)"
	exit 1
    fi

    local uki="$ktest_kernel_binary/uki.efi"
    local osrel="$ktest_kernel_binary/uki.osrel"
    local kernel_version=$(cat "$ktest_kernel_build/include/config/kernel.release")

    cat > "$osrel" <<EOF
ID=ktest
NAME="ktest"
PRETTY_NAME="ktest UKI ($uki_arch)"
VERSION_ID=$kernel_version
EOF

    rm -f "$uki"
    ukify build						\
	--linux="$ktest_kernel_binary/vmlinuz"		\
	--initrd="$ktest_kernel_binary/initramfs"	\
	--os-release="@$osrel"				\
	--uname="$kernel_version"			\
	--efi-arch="$uki_arch"				\
	--output="$uki"
}
