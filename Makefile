# my-xymon-extensions - top-level build entry points.
# Must stay portable between GNU make (Linux) and BSD make (FreeBSD):
# no GNU-make-only functions, plain targets and shell commands only.

SHELL = /bin/sh

all: test

test: shellcheck unittest

shellcheck:
	shellcheck --shell=sh extensions/*/*.sh standalone/*.sh tests/run.sh tests/smart/fakesmartctl tests/smart/fakemmc tests/disk/fakedf tests/procs/fakeps tests/opkg/fakeopkg tests/dnf/fakednf tests/dnf/fakerpm tests/wifi/fakeiw tests/wifi/fakeubus tests/wifi/fakeiwinfo tests/lxc/fakelxc-ls tests/lxc/fakelxc-info tests/lxc/fakelxc-autostart tests/systemd/fakesystemctl tests/btrfs/fakebtrfs packaging/*/*.sh packaging/deb/postinst packaging/deb-server/postinst packaging/opkg/postinst packaging/opkg/preinst packaging/freebsd/post-install
	shellcheck --shell=sh tests/review/run.sh
	shellcheck --shell=sh tests/libvirt/fakevirsh tests/nfsserver/run.sh tests/nfsserver/sampler.sh tests/nfsserver/bin/* tests/smart/sudoers-check.sh
	shellcheck --shell=sh tests/nfsclient/run.sh
	shellcheck --shell=sh tests/powerline/run.sh tests/powerline/bin/*
	shellcheck --shell=sh tests/fritz-wifi/run.sh tests/fritz-wifi/fakecurl tests/fritz-wifi/bin/*
	shellcheck --shell=sh tests/fritzbox/run.sh tests/fritzbox/fakecurl tests/fritzbox/bin/*
	shellcheck --shell=sh tests/fritz-common/bin/*

unittest:
	sh tests/run.sh

# Optional real-RRD smoke test; collector runtime does not require Python.
graphcheck:
	python3 tests/check-event-graphs.py
	python3 tests/powerline/check-graphs.py
	python3 tests/nfsserver/check-graphs.py
	python3 tests/nfsclient/check-graphs.py

# Packaging targets only work on the matching platform (see CLAUDE.md
# and packaging/README.md). Output lands in build/.
deb:
	sh packaging/deb/build.sh

# The server-side counterpart: drop-in configuration for the Xymon
# server (currently .deb only).
deb-server:
	sh packaging/deb-server/build.sh

rpm:
	sh packaging/rpm/build.sh

freebsd:
	sh packaging/freebsd/build.sh

# The OpenWrt/TurrisOS .ipk is plain tar+gzip and builds anywhere.
opkg:
	sh packaging/opkg/build.sh

clean:
	rm -rf build

.PHONY: all test shellcheck unittest graphcheck deb deb-server rpm freebsd opkg clean
