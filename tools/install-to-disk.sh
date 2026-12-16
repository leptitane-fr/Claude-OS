#!/usr/bin/env bash
#
# Claude OS — copie l'image sur un disque (typiquement l'eMMC du Chromebook).
#
# À lancer depuis la clé USB de démarrage, ou depuis n'importe quel Linux
# disposant de l'image. Le premier démarrage sur le disque cible étend la
# racine à toute sa capacité (claude-os-growfs.service).
#
# USAGE
#   sudo bash tools/install-to-disk.sh [IMAGE] DISQUE
#   sudo bash tools/install-to-disk.sh /dev/mmcblk0        # image = /opt/… ou ./out
#   sudo bash tools/install-to-disk.sh out/claude-os-X.img.zst /dev/mmcblk0
#
# ⚠ EFFACE TOUT LE DISQUE CIBLE. Le script refuse le disque qui porte le
#   système en cours d'exécution, et demande de retaper le nom du disque.
#
set -euo pipefail

die() { printf '\033[31mÉCHEC : %s\033[0m\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "à lancer en root (sudo)."

case $# in
	1) IMG=""; DISK="$1" ;;
	2) IMG="$1"; DISK="$2" ;;
	*) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

if [ -z "$IMG" ]; then
	# Sur la clé de démarrage, le disque porte déjà l'image : on la recopie
	# depuis son propre support, partition par partition (voir plus bas).
	for c in ./out/claude-os-*.img.zst ./out/claude-os-*.img; do
		[ -f "$c" ] && IMG="$c" && break
	done
fi

[ -b "$DISK" ] || die "$DISK n'est pas un périphérique bloc."
case "$DISK" in *[0-9]p[0-9]*|/dev/sd*[0-9]|/dev/mmcblk*[0-9]p*) die "donnez le disque entier, pas une partition : $DISK" ;; esac

ROOT_SRC="$(findmnt -no SOURCE / | sed 's/\[.*//')"
ROOT_DISK="/dev/$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -n1)"
[ "$ROOT_DISK" != "$DISK" ] || die "$DISK porte le système en cours d'exécution."
grep -q "^$DISK" /proc/mounts && die "$DISK a des partitions montées."

SIZE="$(blockdev --getsize64 "$DISK")"
printf '\nDisque cible : %s — %s Go\n' "$DISK" "$((SIZE / 1000000000))"
lsblk -o NAME,SIZE,FSTYPE,LABEL,MODEL "$DISK" | sed 's/^/   /'
[ "$SIZE" -ge $((6 * 1000000000)) ] || die "disque trop petit (< 6 Go)."

if [ -n "$IMG" ]; then
	echo "Image        : $IMG"
else
	# Mode « depuis la clé » : copie du disque de démarrage lui-même.
	SRC_DISK="$ROOT_DISK"
	echo "Source       : $SRC_DISK (la clé de démarrage)"
fi

echo
echo "TOUT LE CONTENU DE $DISK SERA EFFACÉ — y compris ChromeOS s'il y est encore."
printf 'Pour confirmer, retapez le nom du disque (%s) : ' "$DISK"
read -r rep
[ "$rep" = "$DISK" ] || die "confirmation différente — rien n'a été écrit."

if [ -n "$IMG" ]; then
	case "$IMG" in
		*.zst) zstd -dc "$IMG" | dd of="$DISK" bs=4M iflag=fullblock conv=fsync status=progress ;;
		*)     dd if="$IMG" of="$DISK" bs=4M conv=fsync status=progress ;;
	esac
else
	# Seule la zone utile est copiée : fin de la dernière partition.
	END="$(sgdisk -p "$SRC_DISK" | awk '/^ *[0-9]+ / {e=$3} END {print e+1}')"
	dd if="$SRC_DISK" of="$DISK" bs=512 count="$END" conv=fsync status=progress
fi
sync

# Deux disques portant la même étiquette « claude-os » : le noyau choisirait
# au hasard. On renomme la copie ne nous gêne pas ; on prévient seulement.
partprobe "$DISK" 2>/dev/null || true
echo
echo "Terminé. RETIREZ LA CLÉ USB avant de redémarrer : les deux supports"
echo "portent la même étiquette de système de fichiers."
echo "Au premier démarrage, la racine s'étendra à tout l'eMMC."
