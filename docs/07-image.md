# 7. L'image disque

Jusqu'ici, Claude OS s'obtenait en deux temps : installer un Debian 13
minimal à la main, puis lancer `install/provision.sh`. L'image remplace cette
première moitié — c'était la dernière question ouverte de `docs/02` §2.7.

`image/build-image.sh` produit **un fichier `.img` prêt à démarrer** : le même
système que `provision.sh` donne sur la machine, déjà installé.

## 7.1 Ce que contient l'image

| Élément | Choix |
|---|---|
| Table de partitions | GPT, démarrage **UEFI** (firmware MrChromebox) |
| Partition 1 | ESP FAT32, 512 Mo, étiquette `CLAUDE-ESP` — contient `EFI/BOOT/BOOTX64.EFI` |
| Partition 2 | btrfs `zstd`, étiquette `claude-os`, sous-volumes `@` `@home` `@snapshots` `@var-log` |
| Base | Debian 13 « trixie », `debootstrap --variant=minbase`, composants `main` + `non-free-firmware` seulement |
| Bureau | exactement ce que fournit `provision.sh` : labwc + shell GTK4 maison, greetd — ni GNOME, ni KDE, ni XFCE |
| Chargeur | GRUB EFI autonome, délai nul, ligne de commande tirée de `rootfs/etc/default/grub.d/99-claude-os.cfg` |
| Fuseau / langue / clavier | `Europe/Paris`, `fr_FR.UTF-8`, AZERTY |

### Ce que l'image fait de plus que `provision.sh` seul

- **Retire la chaîne de compilation** une fois le shell compilé (gcc, meson,
  tous les paquets `-dev`) : plusieurs centaines de Mo en moins sur l'eMMC. Les
  bibliothèques d'exécution des six binaires sont conservées, vérifiées par
  `ldd`. `KEEP_BUILD_TOOLS=1` désactive ce retrait.
- **Étend la racine au premier démarrage** (`claude-os-growfs.service`) : l'image
  est livrée petite, elle prend toute la place de l'eMMC en une passe.
- **Borne le journal** à 48 Mo, persistant, pour ménager l'eMMC sans perdre les
  journaux de démarrage.
- **Coupe les minuteries APT** (`apt-daily`, `man-db`) : pas de réveil périodique.
- **initramfs en zstd.**
- Compte **verrouillé pour root** ; l'utilisateur est dans `sudo`.
- Dépôt copié dans `/opt/claude-os` : `git pull && sudo bash install/provision.sh`
  continue de fonctionner pour les mises à jour.

## 7.2 Construire

Sur Debian/Ubuntu, en root, avec du réseau (comptez 10 à 20 minutes) :

```sh
sudo apt install debootstrap gdisk btrfs-progs dosfstools mtools \
     grub-efi-amd64-bin grub-common debian-archive-keyring openssl zstd
sudo CLAUDE_OS_PASSWORD='mon-mot-de-passe' bash image/build-image.sh
```

Sortie : `out/claude-os-AAAAMMJJ.img` (brute, 7 Go creux), `.img.zst`
(compressée) et `.sha256`.

Variables utiles : `CLAUDE_OS_USER`, `CLAUDE_OS_PASSWORD`,
`CLAUDE_OS_WIFI_SSID` + `CLAUDE_OS_WIFI_PSK` (profil Wi-Fi pré-enregistré, pour
que Claude Desktop ait du réseau dès le premier démarrage), `DEBIAN_SNAPSHOT`
(construction rigoureusement reproductible), `--no-claude`, `--size`.
**Le mot de passe par défaut est `claude` : à changer.**

Sans machine Linux : le workflow GitHub `.github/workflows/build-image.yml`
construit l'image dans le nuage (onglet *Actions* → *Run workflow*) et la
publie comme artefact.

## 7.3 Essayer, puis installer

**Essai sur clé USB** — rien n'est touché sur la machine :

```sh
sudo dd if=out/claude-os-AAAAMMJJ.img of=/dev/sdX bs=4M status=progress conv=fsync
```

Sur le Chromebook : **Échap** au logo, menu de démarrage, choisir la clé.

**Installation sur l'eMMC**, depuis la clé :

```sh
sudo bash /opt/claude-os/tools/install-to-disk.sh /dev/mmcblk0
```

Le script refuse le disque qui porte le système en cours, exige qu'on retape
le nom du disque, copie l'image, puis demande de **retirer la clé** (deux
supports portant l'étiquette `claude-os` se disputeraient la racine). Au
premier démarrage sur l'eMMC, la racine s'étend à tout le disque.

> L'image **n'écrit jamais le firmware** et ne touche pas à `J1` : le firmware
> UEFI est déjà en place (voir `docs/01`).

## 7.3 bis Depuis Windows (aucun Linux requis)

1. Sur GitHub : onglet **Actions** → *Image Claude OS* → **Run workflow**
   (branche de ton choix). Une heure environ.
2. Télécharger l'artefact `claude-os-image` (un .zip), l'extraire : on obtient
   `claude-os-AAAAMMJJ.img.xz`.
3. **Rufus** (ou balenaEtcher) : choisir ce fichier `.img.xz` directement,
   la clé USB (8 Go minimum), mode *Image disque*, Démarrer.
4. Sur le Chromebook : Échap au logo, choisir la clé. Cela suppose que le
   firmware UEFI MrChromebox soit toujours en place (voir `docs/01`) ; si la
   machine est revenue au firmware d'origine de ChromeOS, il faut d'abord le
   reflasher.

## 7.4 Ce qui a été vérifié, et ce qui ne l'a pas été

**Vérifié** (QEMU + OVMF, noyau 6.12) : démarrage UEFI → GRUB → noyau →
systemd ; extension de la racine au premier démarrage ; greetd → labwc → écran
de connexion → ouverture de session → dock et barre d'état. Ce banc d'essai a
mis au jour les deux causes de l'incident de `docs/06` (voir son addendum).

**Non vérifié — seule la machine peut le dire :** Wi-Fi et Bluetooth Realtek,
**audio** (haut-parleurs), tactile, décodage vidéo matériel, autonomie, les
touches de la rangée supérieure. Dans la VM, le texte des composants du shell
ne s'est pas affiché (icônes et fonds, si) ; le rendu y est logiciel
(llvmpipe) et la cause n'a pas été isolée : **à contrôler en premier sur la
vraie machine**. Les mesures de mémoire de la VM (~780 Mo utilisés, dont
~190 Mo par processus du shell) sont faussées par ce rendu logiciel et ne
préjugent pas de l'empreinte sur le GPU Intel.

## 7.5 Limites connues

- La construction **assemble** l'image ; la validation réelle reste celle de
  `tools/validate-install.sh` sur la machine — audio en premier.
- Le clavier de la console texte (TTY) reste en QWERTY : l'unité de configuration
  de la console n'est pas installée. Sans effet sur le bureau (AZERTY via XKB).
- `BOOTX64.EFI` est une image GRUB autonome : une mise à jour du paquet GRUB ne
  la remplace pas. C'est voulu (aucune dépendance à la NVRAM), et sans conséquence
  tant que GRUB fonctionne ; reconstruire l'image sinon.
- Pas de Secure Boot : le firmware MrChromebox ne l'utilise pas.
- Cowork (QEMU/KVM) reste écarté, comme dans `provision.sh`.
