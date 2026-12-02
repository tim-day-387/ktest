#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only

#
# Host side of tcp-tls.ktest: fetch tlshd for the VM (which has no network
# of its own to speak of), then run tools/lustre_tcp_client.py against the
# VM's ksocklnd, which was loaded with tls=1.  The exit status is left in
# $ktest_helper_dir/result.
#

set -u

client="$ktest_dir/tools/lustre_tcp_client.py"
dir="$ktest_helper_dir"
out="$dir/copies"
# the VM's root image is Ubuntu 24.04
deb="http://archive.ubuntu.com/ubuntu/pool/universe/k/ktls-utils/ktls-utils_0.9-2build2_amd64.deb"
rc=0

function fetch_tlshd()
{
    mkdir -p "$dir/deb" &&
	curl -fsSL --max-time 60 -o "$dir/deb/ktls-utils.deb" "$deb" &&
	dpkg-deb -x "$dir/deb/ktls-utils.deb" "$dir/deb" &&
	cp "$dir/deb/usr/sbin/tlshd" "$dir/tlshd.tmp" &&
	mv "$dir/tlshd.tmp" "$dir/tlshd"
}

function run_client()
{
    echo "== lustre_tcp_client.py $*"
    python3 "$client" --server "$server" --timeout 20 "$@"
}

function check()
{
    if "$@"; then
	echo "== PASS: $*"
    else
	echo "== FAIL: $*"
	rc=1
    fi
}

function copy_and_verify()
{
    local path

    run_client --tls-ca "$dir/ca.pem" \
	--copy-file tcptest/MANIFEST "$out/MANIFEST" || return 1

    while read -r _ path; do
	run_client --tls-ca "$dir/ca.pem" \
	    --copy-file "tcptest/$path" "$out/$path" ||
	    echo "== copy failed: $path"
    done < "$out/MANIFEST"

    (cd "$out" && md5sum -c MANIFEST)
}

# A server that wants TLS has no use for a HELLO in the clear
function plain_client_fails()
{
    ! run_client
}

# and the client does check who it is talking to
function wrong_ca_fails()
{
    ! run_client --tls-ca "$dir/other-ca.pem"
}

function run_checks()
{
    mkdir -p "$out"

    check run_client --tls-ca "$dir/ca.pem"
    check copy_and_verify
    check plain_client_fails
    check wrong_ca_fails
    # and the server is still there afterwards
    check run_client --tls-ca "$dir/ca.pem"
}

if ! fetch_tlshd > "$dir/fetch.log" 2>&1; then
    echo "failed" > "$dir/tlshd-failed"
fi

until [[ -f "$dir/server" ]]; do
    sleep 1
done
server="$(cat "$dir/server")"

# for the VM's ksocklnd to connect to, in test_2_tls_client
python3 "$ktest_dir/tools/lustre_tcp_ping_server.py" --tls-cert "$dir/peer.pem" \
    --tls-key "$dir/peer.key" --tls-ca "$dir/ca.pem" \
    > "$dir/ping-server.log" 2>&1 &

run_checks > "$dir/client.log" 2>&1

echo "$rc" > "$dir/result.tmp"
mv "$dir/result.tmp" "$dir/result"
