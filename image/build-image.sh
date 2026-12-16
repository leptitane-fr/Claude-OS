#!/usr/bin/env bash
#
# Claude OS — constructeur d'image
#
# Produit out/claude-os-<date>.img : une image disque UEFI complète (GPT,
# ESP FAT32 + racine btrfs zstd à sous-volumes), Debian 13 « trixie » déjà
# transformée en Claude OS par install/provision.sh. Elle se copie telle quelle
# sur une clé USB (démarrage de test) ou sur l'eMMC du Chromebook
# (tools/install-to-disk.sh).
#
# Reproductible : même dépôt + même instantané Debian => même système.
#
# USAGE (en root, sur Debian/Ubuntu avec accès réseau)
#   sudo bash image/build-image.sh
#   sudo bash image/build-image.sh --no-claude      # sans Claude Desktop
#   sudo bash image/build-image.sh --size 10G       # taille de l'image
#
# VARIABLES (toutes facultatives)
#   CLAUDE_OS_USER       compte créé               (défaut : claude)
#   CLAUDE_OS_PASSWORD   son mot de passe          (défaut : claude — À CHANGER)
#   CLAUDE_OS_WIFI_SSID  \ profil Wi-Fi pré-enregistré, pour que le premier
#   CLAUDE_OS_WIFI_PSK   / démarrage ait déjà du réseau (jamais commité)
#   CLAUDE_OS_HOSTNAME   nom de la machine         (défaut : claude-os)
#   CLAUDE_OS_TZ         fuseau horaire            (défaut : Europe/Paris)
#   DEBIAN_MIRROR        miroir                    (défaut : deb.debian.org)
#   DEBIAN_SNAPSHOT      horodatage snapshot.debian.org (ex. 20261201T000000Z)
#                        pour une construction rigoureusement reproductible
#   CLAUDE_OS_EXTRA_CA   certificat(s) PEM à faire approuver pendant la construction
#                        (proxy d'entreprise qui intercepte le TLS) ; retiré ensuite
#   KEEP_BUILD_TOOLS=1   garde le compilateur dans l'image (débogage)
#
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${OUT_DIR:-$REPO_DIR/out}"
WORK_DIR="${WORK_DIR:-$REPO_DIR/build}"

IMG_SIZE="${IMG_SIZE:-8G}"
WITH_CLAUDE=1
SUITE=trixie
USERNAME="${CLAUDE_OS_USER:-claude}"
PASSWORD="${CLAUDE_OS_PASSWORD:-claude}"
HOSTNAME_="${CLAUDE_OS_HOSTNAME:-claude-os}"
TZ_="${CLAUDE_OS_TZ:-Europe/Paris}"
MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"
if [ -n "${DEBIAN_SNAPSHOT:-}" ]; then
	MIRROR="http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT}"
fi
STAMP="$(date -u +%Y%m%d)"
IMG="$OUT_DIR/claude-os-$STAMP.img"

while [ $# -gt 0 ]; do
	case "$1" in
		--no-claude) WITH_CLAUDE=0 ;;
		--size)      IMG_SIZE="${2:?taille manquante}"; shift ;;
		-h|--help)   sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "Option inconnue : $1" >&2; exit 2 ;;
	esac
	shift
done

say()  { printf '\n\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    \033[33m! %s\033[0m\n' "$*"; }
die()  { printf '\n\033[31mÉCHEC : %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "à lancer en root :  sudo bash image/build-image.sh"
[ "$(uname -m)" = x86_64 ] || die "construction prévue sur x86_64 (cible amd64)."

for t in debootstrap sgdisk losetup mkfs.btrfs mkfs.vfat btrfs grub-mkimage \
         openssl chroot zstd xz mcopy; do
	command -v "$t" >/dev/null 2>&1 || die "outil manquant : $t
      apt install debootstrap gdisk btrfs-progs dosfstools mtools grub-efi-amd64-bin \\
                  grub-common openssl zstd debian-archive-keyring"
done
[ -d /usr/lib/grub/x86_64-efi ] || die "modules GRUB EFI absents : apt install grub-efi-amd64-bin"
[ -f /usr/share/keyrings/debian-archive-keyring.gpg ] || \
	die "trousseau Debian absent : apt install debian-archive-keyring"

ROOT="$WORK_DIR/root"
LOOP_ESP=""; LOOP_ROOT=""
MOUNTS=()

cleanup() {
	set +e
	for ((i=${#MOUNTS[@]}-1; i>=0; i--)); do umount -R "${MOUNTS[i]}" 2>/dev/null || umount -l "${MOUNTS[i]}" 2>/dev/null; done
	[ -n "$LOOP_ESP" ]  && losetup -d "$LOOP_ESP"  2>/dev/null
	[ -n "$LOOP_ROOT" ] && losetup -d "$LOOP_ROOT" 2>/dev/null
}
trap cleanup EXIT

mnt() { MOUNTS+=("$2"); mount "${@:3}" "$1" "$2"; }

# ------------------------------------------------------------ disque vierge

say "Disque : $IMG ($IMG_SIZE, sparse)"
mkdir -p "$OUT_DIR" "$WORK_DIR"
rm -rf "$ROOT"; mkdir -p "$ROOT"
rm -f "$IMG"; truncate -s "$IMG_SIZE" "$IMG"

sgdisk -o "$IMG" >/dev/null
sgdisk -n 1:1MiB:+512MiB -t 1:ef00 -c 1:ESP        "$IMG" >/dev/null
sgdisk -n 2:0:0           -t 2:8300 -c 2:claude-os "$IMG" >/dev/null

# Les partitions sont adressées par décalage (losetup -o) plutôt que par
# /dev/loopNp1 : cela marche aussi dans un conteneur sans udev (CI).
part_geom() { sgdisk -i "$1" "$IMG" | awk -v k="$2" '
	/^First sector:/ {f=$3} /^Last sector:/ {l=$3}
	END { if (k=="off") print f*512; else print (l-f+1)*512 }'; }
LOOP_ESP="$(losetup --find --show -o "$(part_geom 1 off)" --sizelimit "$(part_geom 1 size)" "$IMG")"
LOOP_ROOT="$(losetup --find --show -o "$(part_geom 2 off)" --sizelimit "$(part_geom 2 size)" "$IMG")"

mkfs.vfat -F32 -n CLAUDE-ESP "$LOOP_ESP" >/dev/null
mkfs.btrfs -q -f -L claude-os "$LOOP_ROOT"

# Sous-volumes (docs/02 §2.5) : @ racine, @home, @snapshots, @var-log. Les
# snapshots de @ n'emportent ainsi ni les documents ni les journaux.
BTRFS_BUILD="compress-force=zstd:6,noatime"
mount -o "$BTRFS_BUILD" "$LOOP_ROOT" "$ROOT"
for sv in @ @home @snapshots @var-log; do btrfs subvolume create "$ROOT/$sv" >/dev/null; done
umount "$ROOT"

mnt "$LOOP_ROOT" "$ROOT" -o "$BTRFS_BUILD,subvol=@"
mkdir -p "$ROOT"/{home,.snapshots,var/log,boot/efi}
mnt "$LOOP_ROOT" "$ROOT/home"       -o "$BTRFS_BUILD,subvol=@home"
mnt "$LOOP_ROOT" "$ROOT/.snapshots" -o "$BTRFS_BUILD,subvol=@snapshots"
mnt "$LOOP_ROOT" "$ROOT/var/log"    -o "$BTRFS_BUILD,subvol=@var-log"
# L'ESP n'est pas montée : on y écrit avec mtools (voir « Chargeur de démarrage »).
# Cela évite de dépendre du module vfat de la machine de construction.

# --------------------------------------------------------------- debootstrap

say "Debian $SUITE minimale ($MIRROR)"

BASE_PKGS="systemd-sysv,udev,dbus,init-system-helpers,linux-image-amd64,initramfs-tools,zstd,btrfs-progs,dosfstools,gdisk,sudo,locales,tzdata,keyboard-configuration,kbd,ca-certificates,curl,gnupg,iproute2,iputils-ping,less,kmod,procps,pciutils,usbutils,systemd-timesyncd,iw,wpasupplicant,rfkill"
debootstrap --variant=minbase --arch=amd64 --include="$BASE_PKGS" \
	--components=main,non-free-firmware \
	"$SUITE" "$ROOT" "$MIRROR" >"$WORK_DIR/debootstrap.log" 2>&1 \
	|| { tail -n 25 "$WORK_DIR/debootstrap.log" >&2; die "debootstrap a échoué (journal : $WORK_DIR/debootstrap.log)"; }
info "base installée ($(du -sm "$ROOT" | cut -f1) Mo avant compression)"

# Sources APT : on retient non-free-firmware (Wi-Fi Realtek, SOF audio) et
# rien d'autre, ni contrib ni non-free.
cat > "$ROOT/etc/apt/sources.list" <<EOF
deb http://deb.debian.org/debian $SUITE main non-free-firmware
deb http://deb.debian.org/debian $SUITE-updates main non-free-firmware
deb http://security.debian.org/debian-security $SUITE-security main non-free-firmware
EOF

# ---------------------------------------------------------- système de base

say "Configuration de base"

echo "$HOSTNAME_" > "$ROOT/etc/hostname"
printf '127.0.0.1\tlocalhost\n127.0.1.1\t%s\n' "$HOSTNAME_" > "$ROOT/etc/hosts"

cat > "$ROOT/etc/fstab" <<EOF
# Claude OS — par étiquette : le même support marche en USB comme en eMMC.
LABEL=claude-os  /            btrfs  subvol=@,compress=zstd:1,noatime,ssd,discard=async  0 0
LABEL=claude-os  /home        btrfs  subvol=@home,compress=zstd:1,noatime,ssd,discard=async  0 0
LABEL=claude-os  /.snapshots  btrfs  subvol=@snapshots,compress=zstd:1,noatime,ssd,discard=async  0 0
LABEL=claude-os  /var/log     btrfs  subvol=@var-log,compress=zstd:1,noatime,ssd,discard=async  0 0
LABEL=CLAUDE-ESP /boot/efi    vfat   umask=0077,noatime  0 2
EOF

# Fuseau, langue, clavier : Chromebook français, AZERTY.
ln -sf "/usr/share/zoneinfo/$TZ_" "$ROOT/etc/localtime"
echo "$TZ_" > "$ROOT/etc/timezone"
sed -i 's/^# *\(fr_FR.UTF-8 UTF-8\)/\1/' "$ROOT/etc/locale.gen"
grep -q '^fr_FR.UTF-8' "$ROOT/etc/locale.gen" || echo 'fr_FR.UTF-8 UTF-8' >> "$ROOT/etc/locale.gen"
echo 'LANG=fr_FR.UTF-8' > "$ROOT/etc/default/locale"
cat > "$ROOT/etc/default/keyboard" <<'EOF'
XKBMODEL="pc105"
XKBLAYOUT="fr"
XKBVARIANT=""
XKBOPTIONS=""
BACKSPACE="guess"
EOF
printf 'KEYMAP=fr\n' > "$ROOT/etc/vconsole.conf"

# Fichiers propres à l'image (service d'agrandissement, journald, initramfs).
cp -a "$REPO_DIR/image/overlay/." "$ROOT/"

# Le dépôt entier est copié dans la racine pour que provision.sh s'exécute en
# place ; il reste dans l'image sous /opt/claude-os (mise à jour : git pull).
mkdir -p "$ROOT/opt/claude-os"
tar -C "$REPO_DIR" --exclude=.git --exclude=build --exclude=out --exclude='*.img*' \
	--exclude=shell/build -cf - . | tar -C "$ROOT/opt/claude-os" -xf -

# ------------------------------------------------------------------- chroot

for d in proc sys dev dev/pts; do
	mkdir -p "$ROOT/$d"
done
mnt proc "$ROOT/proc" -t proc
mnt sysfs "$ROOT/sys" -t sysfs
mnt /dev "$ROOT/dev" --rbind
mkdir -p "$ROOT/run/systemd"
# Résolution DNS pendant la construction seulement.
[ -e "$ROOT/etc/resolv.conf" ] && mv "$ROOT/etc/resolv.conf" "$ROOT/etc/resolv.conf.image"
cp -L /etc/resolv.conf "$ROOT/etc/resolv.conf"
# Empêche les paquets de lancer des démons dans le chroot.
printf '#!/bin/sh\nexit 101\n' > "$ROOT/usr/sbin/policy-rc.d"; chmod +x "$ROOT/usr/sbin/policy-rc.d"

CH() { chroot "$ROOT" /usr/bin/env -i HOME=/root TERM=xterm \
	PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
	DEBIAN_FRONTEND=noninteractive LC_ALL=C "$@"; }

if [ -n "${CLAUDE_OS_EXTRA_CA:-}" ]; then
	[ -f "$CLAUDE_OS_EXTRA_CA" ] || die "CLAUDE_OS_EXTRA_CA : fichier introuvable"
	info "autorité de confiance supplémentaire (construction seulement)"
	mkdir -p "$ROOT/usr/local/share/ca-certificates"
	cp "$CLAUDE_OS_EXTRA_CA" "$ROOT/usr/local/share/ca-certificates/build-extra.crt"
	CH update-ca-certificates >/dev/null 2>&1
fi

CH locale-gen >/dev/null
CH apt-get update -qq

say "Compte « $USERNAME »"
CH useradd -m -s /bin/bash -G sudo,audio,video,render,input,netdev,plugdev "$USERNAME" 2>/dev/null \
	|| CH useradd -m -s /bin/bash -G sudo,audio,video,render,input "$USERNAME"
HASH="$(openssl passwd -6 "$PASSWORD")"
CH usermod -p "$HASH" "$USERNAME"
CH passwd -l root >/dev/null
[ "$PASSWORD" = claude ] && warn "mot de passe par défaut (« claude ») : à changer au premier démarrage (passwd)"

if [ -n "${CLAUDE_OS_WIFI_SSID:-}" ] && [ -n "${CLAUDE_OS_WIFI_PSK:-}" ]; then
	info "profil Wi-Fi « $CLAUDE_OS_WIFI_SSID » pré-enregistré"
	mkdir -p "$ROOT/etc/NetworkManager/system-connections"
	NMF="$ROOT/etc/NetworkManager/system-connections/preconfigure.nmconnection"
	cat > "$NMF" <<EOF
[connection]
id=$CLAUDE_OS_WIFI_SSID
uuid=$(cat /proc/sys/kernel/random/uuid)
type=wifi
autoconnect=true

[wifi]
mode=infrastructure
ssid=$CLAUDE_OS_WIFI_SSID

[wifi-security]
key-mgmt=wpa-psk
psk=$CLAUDE_OS_WIFI_PSK

[ipv4]
method=auto

[ipv6]
method=auto
EOF
	chmod 600 "$NMF"
fi

# -------------------------------------------------------------- provisioning

say "Provisionnement (install/provision.sh) — c'est l'étape longue"

PROV_ARGS=(--user "$USERNAME")
[ "$WITH_CLAUDE" -eq 1 ] || PROV_ARGS+=(--no-claude)
mkdir -p "$ROOT/etc/X11"   # provision.sh y écrit default-display-manager
CH bash /opt/claude-os/install/provision.sh "${PROV_ARGS[@]}" \
	2>&1 | tee "$WORK_DIR/provision.log" | sed 's/^/    /' \
	|| die "provision.sh a échoué (journal : $WORK_DIR/provision.log)"

# ------------------------------------------------- allègement : outils de build

if [ "${KEEP_BUILD_TOOLS:-0}" != 1 ]; then
	say "Retrait de la chaîne de compilation"
	# Les six binaires du shell sont compilés : on retire gcc, meson et les
	# en-têtes (plusieurs centaines de Mo), mais on garde les bibliothèques
	# d'exécution que ces binaires utilisent, marquées « manuelles » pour que
	# autoremove n'y touche pas.
	# ldd donne des chemins « /lib/… » que dpkg -S ne connaît pas (usr fusionné :
	# les fichiers sont déclarés sous /usr/lib). On les ramène sous /usr.
	KEEP="$(for b in "$ROOT"/usr/bin/claude-os-*; do
			[ -x "$b" ] && [ ! -d "$b" ] || continue
			CH ldd "/usr/bin/$(basename "$b")" 2>/dev/null | awk '/=>/ {print $3}'
		done | sed -e 's#^/lib/#/usr/lib/#' -e 's#^/lib64/#/usr/lib64/#' | sort -u)" || true
	PKG_KEEP="$(printf '%s\n' $KEEP | xargs -r -n50 chroot "$ROOT" dpkg -S 2>/dev/null \
		| cut -d: -f1 | sort -u | tr '\n' ' ')" || true
	[ -n "$PKG_KEEP" ] || die "impossible de déterminer les bibliothèques à conserver"
	CH apt-mark manual $PKG_KEEP >/dev/null
	CH apt-get purge -y -qq build-essential meson ninja-build pkgconf libgtk-4-dev \
		libgtk4-layer-shell-dev libwayland-dev libwayland-bin libjson-glib-dev >/dev/null 2>&1 || true
	CH apt-get autoremove -y -qq --purge >/dev/null 2>&1 || true
	for b in "$ROOT"/usr/bin/claude-os-*; do
		[ -x "$b" ] && [ ! -d "$b" ] || continue
		# Un binaire à qui il manque une bibliothèque ferait un écran noir.
		if CH ldd "/usr/bin/$(basename "$b")" 2>&1 | grep -q 'not found'; then
			die "$(basename "$b") a perdu une bibliothèque lors de l'allègement"
		fi
	done
	info "chaîne de compilation retirée, binaires du shell vérifiés"
fi

# -------------------------------------------------------- démarrage (GRUB)

say "Chargeur de démarrage"

CH apt-get install -y -qq --no-install-recommends grub-common grub-efi-amd64-bin >/dev/null
CH systemctl enable claude-os-growfs.service NetworkManager.service systemd-timesyncd.service >/dev/null 2>&1 || true
# Pas de recherche de mise à jour de bases de données au démarrage, etc.
CH systemctl disable apt-daily.timer apt-daily-upgrade.timer man-db.timer >/dev/null 2>&1 || true
# « enable NetworkManager » réarme wait-online (Also=) : il retarderait le
# démarrage jusqu'à l'obtention d'un réseau, dont rien ici ne dépend.
CH systemctl disable NetworkManager-wait-online.service grub-common.service >/dev/null 2>&1 || true

KVER="$(basename "$(ls "$ROOT"/boot/vmlinuz-* | sort -V | tail -n1)" | sed 's/^vmlinuz-//')"
[ -n "$KVER" ] || die "aucun noyau installé"
info "noyau : $KVER"
CH update-initramfs -u -k "$KVER" >/dev/null 2>&1 || die "update-initramfs a échoué"

# Paramètres noyau : on lit le fichier livré par le dépôt, qui reste la
# source unique (docs/05 §5.3).
CMD_EXTRA="$(GRUB_CMDLINE_LINUX_DEFAULT="" bash -c '. "$1"; printf "%s" "$GRUB_CMDLINE_LINUX_DEFAULT"' _ \
	"$REPO_DIR/rootfs/etc/default/grub.d/99-claude-os.cfg" | sed 's/^ *//')"
CMDLINE="root=LABEL=claude-os rootflags=subvol=@ rw quiet loglevel=3 $CMD_EXTRA"
info "ligne de commande : $CMDLINE"

mkdir -p "$ROOT/boot/grub"
cat > "$ROOT/boot/grub/grub.cfg" <<EOF
# Généré par image/build-image.sh. Après la première mise à jour du noyau,
# « update-grub » le remplace par un fichier équivalent.
set default=0
set timeout=0
set timeout_style=hidden
menuentry "Claude OS" {
	search --no-floppy --label claude-os --set=root
	linux  /@/boot/vmlinuz-$KVER $CMDLINE
	initrd /@/boot/initrd.img-$KVER
}
menuentry "Claude OS (mode sans échec — journal détaillé)" {
	search --no-floppy --label claude-os --set=root
	linux  /@/boot/vmlinuz-$KVER root=LABEL=claude-os rootflags=subvol=@ rw loglevel=7 systemd.log_level=debug
	initrd /@/boot/initrd.img-$KVER
}
EOF
# Les chemins « /@/boot » sont ceux vus depuis la racine du volume btrfs ;
# l'étiquette de la ligne « search » ci-dessus désigne ce volume.

# Image EFI autonome (aucune dépendance à grub-install ni à NVRAM) : chemin
# de repli standard EFI/BOOT/BOOTX64.EFI, que lit tout micrologiciel UEFI.
EMB="$WORK_DIR/embedded.cfg"
cat > "$EMB" <<'EOF'
search --no-floppy --label claude-os --set=root
set prefix=($root)/@/boot/grub
configfile $prefix/grub.cfg
EOF
EFI_BIN="$WORK_DIR/BOOTX64.EFI"
grub-mkimage -O x86_64-efi -o "$EFI_BIN" -c "$EMB" \
	-p '/@/boot/grub' \
	part_gpt part_msdos fat btrfs zstd search search_label normal configfile \
	linux echo test all_video gzio >/dev/null
mmd   -i "$LOOP_ESP" ::/EFI ::/EFI/BOOT
mcopy -i "$LOOP_ESP" "$EFI_BIN" ::/EFI/BOOT/BOOTX64.EFI
info "BOOTX64.EFI écrit dans l'ESP ($(stat -c %s "$EFI_BIN") octets)"

# ------------------------------------------------------------------ nettoyage

say "Nettoyage"
CH apt-get clean
if [ -f "$ROOT/usr/local/share/ca-certificates/build-extra.crt" ]; then
	rm -f "$ROOT/usr/local/share/ca-certificates/build-extra.crt"
	CH update-ca-certificates --fresh >/dev/null 2>&1
fi
rm -f "$ROOT/usr/sbin/policy-rc.d" "$ROOT/etc/resolv.conf"
[ -e "$ROOT/etc/resolv.conf.image" ] && mv "$ROOT/etc/resolv.conf.image" "$ROOT/etc/resolv.conf" \
	|| ln -sf ../run/NetworkManager/resolv.conf "$ROOT/etc/resolv.conf"
rm -rf "$ROOT"/var/lib/apt/lists/* "$ROOT"/var/cache/apt/* "$ROOT"/tmp/* \
       "$ROOT"/var/log/apt "$ROOT"/var/log/journal/* 2>/dev/null || true
find "$ROOT/var/log" -maxdepth 1 -name '*.log' -delete 2>/dev/null || true
# Le journal du greeter doit exister et appartenir à _greetd : le greeter
# tourne sans droit d'écriture sur /var/log (voir claude-os-greeter).
G_UID="$(chroot "$ROOT" id -u _greetd 2>/dev/null || true)"
if [ -n "$G_UID" ]; then
	install -o "$G_UID" -g "$G_UID" -m 640 /dev/null "$ROOT/var/log/claude-os-connexion.log"
fi
: > "$ROOT/etc/machine-id"          # régénéré au premier démarrage
rm -f "$ROOT/var/lib/dbus/machine-id"
rm -rf "$ROOT/opt/claude-os/shell/build"
chroot "$ROOT" chown -R "$USERNAME:$USERNAME" /home/"$USERNAME" 2>/dev/null || true

info "taille de l'arbre : $(du -sm --exclude=proc --exclude=sys --exclude=dev "$ROOT" | cut -f1) Mo (non compressé)"
btrfs filesystem usage -b "$ROOT" 2>/dev/null | awk '/Used:/ {printf "    utilisé sur disque (compressé) : %d Mo\n", $2/1048576; exit}'

# -------------------------------------------------------------- finalisation

say "Démontage et compression"
cleanup; trap - EXIT; LOOP_ESP=""; LOOP_ROOT=""; MOUNTS=()

# btrfs a été formaté sur toute la partition : on conserve l'image brute pour
# le flash, et on livre aussi une version zstd (+ somme de contrôle).
( cd "$OUT_DIR" && zstd -q -T0 -19 --force "$(basename "$IMG")" -o "$(basename "$IMG").zst" \
	&& xz -T0 -6 -k --force "$(basename "$IMG")" \
	&& sha256sum "$(basename "$IMG")" "$(basename "$IMG").zst" "$(basename "$IMG").xz" > "claude-os-$STAMP.sha256" )

say "Terminé"
ls -lh "$OUT_DIR"/claude-os-"$STAMP".*
cat <<EOF

    Essai sur clé USB (⚠ remplace tout le contenu de la clé) :
      sudo dd if=$IMG of=/dev/sdX bs=4M status=progress conv=fsync
    puis démarrer le Chromebook sur la clé (Échap au logo → menu de démarrage).

    Installation sur l'eMMC, depuis la clé :
      sudo bash /opt/claude-os/tools/install-to-disk.sh /dev/mmcblk0

    Compte : $USERNAME  (mot de passe : celui fixé à la construction)
EOF
