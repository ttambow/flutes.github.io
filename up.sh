#!/bin/sh
# up.sh — update (or release-upgrade) Debian/Ubuntu, Fedora, Alpine, FreeBSD, OpenBSD
#
#   curl -fsSL https://HOST/up.sh | sh                       # auto-detect, routine update
#   curl -fsSL https://HOST/up.sh | sh -s -- -o freebsd -y   # force OS, no prompts
#   fetch -o - https://HOST/up.sh | sh -s -- -r 15.2         # FreeBSD minor upgrade
#   ftp -o - https://HOST/up.sh | sh -s -- -r next           # OpenBSD sysupgrade
#
#   -o OS      debian | fedora | alpine | freebsd | openbsd   (default: detect)
#   -r REL     release upgrade:  freebsd X.Y   fedora N   alpine 3.N   openbsd next|snap
#   -y         assume yes
#   -n         FreeBSD: skip ZFS boot environment
#   -l PATH    FreeBSD: copy new /boot/loader.efi to PATH on the ESP
#
# All code lives in functions; main runs on the last line, so a truncated
# download executes nothing.

set -eu

say() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
run() { say "$*"; $SU "$@"; }

confirm() {
	[ -n "$YES" ] && return 0
	printf '%s [y/N] ' "$1"; read -r a
	case "$a" in y|Y|yes) return 0 ;; *) return 1 ;; esac
}

detect_os() {
	case "$(uname -s)" in
	FreeBSD) echo freebsd; return ;;
	OpenBSD) echo openbsd; return ;;
	Linux) ;;
	*) die "unsupported OS: $(uname -s)" ;;
	esac
	ID=""; ID_LIKE=""
	# shellcheck disable=SC1091
	[ -r /etc/os-release ] && . /etc/os-release
	for i in $ID $ID_LIKE; do
		case "$i" in
		debian|ubuntu) echo debian; return ;;
		fedora|rhel|centos) echo fedora; return ;;
		alpine) echo alpine; return ;;
		esac
	done
	# last resort: whichever package manager exists
	if have apt-get; then echo debian
	elif have dnf; then echo fedora
	elif have apk; then echo alpine
	else die "can't detect distro (ID=$ID); pass -o"; fi
}

need_reboot() { say "REBOOT NEEDED: $*"; }

# ---------------------------------------------------------------- Debian/Ubuntu
up_debian() {
	have apt-get || die "apt-get not found"
	[ -n "$RELEASE" ] && die "Debian release upgrades need sources.list edits; do them by hand (see release notes)"
	[ -n "$YES" ] && export DEBIAN_FRONTEND=noninteractive
	run apt-get update
	run apt-get $YES full-upgrade
	latest=$(ls /boot/vmlinuz-* 2>/dev/null | sed 's|.*/vmlinuz-||' | sort -V | tail -n1)
	if [ -f /var/run/reboot-required ] || { [ -n "$latest" ] && [ "$latest" != "$(uname -r)" ]; }; then
		need_reboot "kernel ${latest:-?} installed, running $(uname -r)"
	fi
}

# ---------------------------------------------------------------- Fedora
up_fedora() {
	have dnf || die "dnf not found"
	run dnf $YES upgrade --refresh
	if [ -n "$RELEASE" ]; then
		case "$RELEASE" in *[!0-9]*) die "-r wants a Fedora number, e.g. 46" ;; esac
		run dnf $YES system-upgrade download --releasever="$RELEASE"
		if confirm "Reboot now into the offline upgrade to Fedora $RELEASE?"; then
			run dnf system-upgrade reboot
		else
			say "later: $SU dnf system-upgrade reboot"
		fi
		return
	fi
	newest=$(rpm -q --last kernel-core 2>/dev/null | head -n1 | awk '{print $1}')
	if [ -n "$newest" ] && [ "$newest" != "kernel-core-$(uname -r)" ]; then
		need_reboot "$newest installed, running $(uname -r)"
	fi
}

# ---------------------------------------------------------------- Alpine
up_alpine() {
	have apk || die "apk not found"
	if [ -n "$RELEASE" ]; then
		case "$RELEASE" in 3.[0-9]*|edge) ;; *) die "-r wants 3.N or edge" ;; esac
		run cp /etc/apk/repositories /etc/apk/repositories.bak
		run sed -i -E "s#/(v[0-9]+\.[0-9]+|edge)/#/$( [ "$RELEASE" = edge ] && echo edge || echo "v$RELEASE")/#" /etc/apk/repositories
		say "repositories now:"; cat /etc/apk/repositories
		run apk update
		run apk upgrade --available
	else
		run apk update
		run apk upgrade
	fi
	[ -d "/lib/modules/$(uname -r)" ] || need_reboot "running kernel's modules were replaced"
}

# ---------------------------------------------------------------- OpenBSD
up_openbsd() {
	if [ -n "$RELEASE" ]; then
		case "$RELEASE" in
		next) F="" ;; snap) F="-s" ;; *) die "-r wants next or snap" ;;
		esac
		confirm "sysupgrade $F will download sets and REBOOT automatically. Continue?" || exit 1
		run sysupgrade $F
		return
	fi
	before=$(syspatch -l 2>/dev/null | wc -l)
	run syspatch || say "syspatch not available (-current or unsupported arch?)"
	after=$(syspatch -l 2>/dev/null | wc -l)
	run fw_update
	if [ -n "$YES" ]; then run pkg_add -u -I; else run pkg_add -u; fi
	[ "$after" -gt "$before" ] && need_reboot "syspatch applied $((after - before)) patch(es)"
	return 0
}

# ---------------------------------------------------------------- FreeBSD
up_freebsd() {
	base=$(pkg which -q /bin/sh 2>/dev/null || true)
	case "$base" in FreeBSD-*) PKGBASE=1 ;; *) PKGBASE=0 ;; esac
	say "FreeBSD $(freebsd-version -u), pkgbase=$PKGBASE"

	if [ "$NOBE" -eq 0 ] && have bectl && bectl check >/dev/null 2>&1; then
		BE="pre-up-$(date +%Y%m%d-%H%M%S)"
		run bectl create "$BE"
		say "rollback: bectl activate $BE && reboot"
	fi

	if [ "$PKGBASE" -eq 0 ]; then
		if [ -n "$RELEASE" ]; then
			run freebsd-update upgrade -r "$RELEASE-RELEASE"
			run freebsd-update install
			need_reboot "then run: freebsd-update install && pkg upgrade && freebsd-update install"
			return
		fi
		run freebsd-update fetch install || true
		run pkg upgrade $YES
	elif [ -z "$RELEASE" ]; then
		run pkg update
		run pkg upgrade $YES
	else
		cur=$(freebsd-version -u | cut -d- -f1)
		maj=${RELEASE%%.*}; min=${RELEASE#*.}
		case "$maj$min" in *[!0-9]*|"") die "-r wants X.Y" ;; esac
		[ "$maj" = "${cur%%.*}" ] || die "major pkgbase upgrades not supported yet"
		osv=$((maj * 100000 + min * 1000))
		run pkg upgrade $YES -r FreeBSD-ports pkg
		run pkg -oABI="FreeBSD:$maj:$(uname -p)" -oOSVERSION="$osv" upgrade $YES -r FreeBSD-base \
			|| die "base upgrade failed; is FreeBSD-base enabled in /usr/local/etc/pkg/repos/FreeBSD-base.conf?"
		run pkg upgrade $YES -r FreeBSD-ports-kmods || say "no kmods to upgrade"
		run pkg upgrade $YES
	fi

	n=$(find /etc /usr/local/etc -name '*.pkgnew' 2>/dev/null)
	[ -n "$n" ] && { say "merge these .pkgnew configs by hand:"; printf '%s\n' "$n"; }

	if [ -n "$LOADER" ]; then
		[ -f "$LOADER" ] || die "$LOADER missing (ESP mounted?)"
		run cp "$LOADER" "$LOADER.bak"
		run cp /boot/loader.efi "$LOADER"
	elif [ -d /boot/efi ]; then
		find /boot/efi \( -iname 'loader*.efi' -o -iname 'bootx64.efi' \) 2>/dev/null |
		while IFS= read -r f; do
			if cmp -s /boot/loader.efi "$f"; then say "loader current: $f"
			else say "loader differs: $f (use -l $f if it's FreeBSD's, not GRUB's)"; fi
		done
	fi

	[ "$(freebsd-version -k)" != "$(freebsd-version -r)" ] && need_reboot "kernel $(freebsd-version -k) installed"
	return 0
}

main() {
	OS=""; RELEASE=""; YES=""; NOBE=0; LOADER=""
	while getopts "o:r:ynl:h" opt; do
		case "$opt" in
		o) OS=$OPTARG ;;
		r) RELEASE=$OPTARG ;;
		y) YES="-y" ;;
		n) NOBE=1 ;;
		l) LOADER=$OPTARG ;;
		h) echo "usage: up.sh [-o debian|fedora|alpine|freebsd|openbsd] [-r REL] [-y] [-n] [-l PATH]"; exit 0 ;;
		*) die "bad option (-h for help)" ;;
		esac
	done

	# stdin is the curl pipe; point prompts (ours, pkg, apt, sudo) at the terminal
	if [ ! -t 0 ]; then
		if (exec </dev/tty) 2>/dev/null; then exec </dev/tty
		elif [ -z "$YES" ]; then die "no terminal for prompts; re-run with -y"; fi
	fi

	if [ "$(id -u)" -eq 0 ]; then SU=""
	elif have doas; then SU=doas
	elif have sudo; then SU=sudo
	else die "need root, doas or sudo"; fi

	DET=$(detect_os)
	[ -z "$OS" ] && OS=$DET
	[ "$OS" = ubuntu ] && OS=debian
	[ "$OS" = "$DET" ] || die "-o $OS but this system looks like $DET"
	say "os=$OS${RELEASE:+ release-upgrade=$RELEASE}"

	case "$OS" in
	debian|fedora|alpine|freebsd|openbsd) "up_$OS" ;;
	*) die "unknown -o $OS" ;;
	esac
	say "done"
}

main "$@"
