# Raspberry Pi bootstrap example with cloud-init and Ansible

This repository is an example Raspberry Pi bootstrap project for automating first boot, system hardening, Btrfs external storage, and rootful Podman Quadlet deployments via GitOps.

It is intended for Raspberry Pi 4 and Raspberry Pi 5 systems running Ubuntu 26.04 or Raspberry Pi OS Trixie in a local wired lab network:

- Raspberry Pi 4 and Raspberry Pi 5
- Ubuntu 26.04
- Raspberry Pi OS Trixie
- local wired networking on a private LAN

The example requires local customization before use. Update the SSH keys, IP addresses, and network interface names in the cloud-init and Ansible files to match your environment. The committed values are examples only and are not a universal image template or production-ready configuration.

The project does the following:

- sets the hostname from the Pi serial number
- creates a dedicated `automation` user with passwordless sudo
- enables SSH and loads an SSH key
- disables Wi-Fi and Bluetooth by default
- applies Raspberry Pi tuning changes for boot/config stability
- installs common utilities and applies a hardened SSH configuration
- optionally enables UFW (disabled by default)
- configures RAM disks (`tmpfs`) and a 3-subvolume Btrfs external SSD layout (`@storage`, `@containers`, `@backup`) with automated scrubs and daily snapshots
- installs rootful Podman with Quadlet support and automated registry image updates
- runs a systemd-driven GitOps sync loop that deploys `.container` Quadlet units directly into `/etc/containers/systemd/`

---

## Repository layout

```text
.
├── ansible.cfg
├── handlers.yml
├── inventory
├── main.yml
├── README.md
├── cloud-init/
│   ├── apply-user-data-to-sd-card.sh
│   ├── network-config-pi01
│   ├── network-config-pi01-ubuntu
│   ├── network-config-pi02
│   ├── network-config-pi02-ubuntu
│   ├── user-data
│   └── user-data-ubuntu
├── group_vars/
│   └── all.yml
└── roles/
    ├── common/
    │   ├── tasks/
    │   |   ├── auto-update.yml
    │   │   └── main.yml
    │   └── templates/
    │       └── custom_aliases.sh.j2
    ├── container-system/
    │   └── tasks/
    │       ├── container_engine.yml
    │       └── main.yml
    ├── firewall/
    │   └── tasks/
    │       └── main.yml
    ├── gitops/
    │   ├── files/
    │   │   └── podman-gitops.yml
    │   ├── handlers/
    │   │   └── main.yml
    │   ├── tasks/
    │   │   └── main.yml
    │   └── templates/
    │       ├── podman-gitops-sync.sh.j2
    │       ├── podman-gitops.service.j2
    │       └── podman-gitops.timer.j2
    └── storage/
        ├── tasks/
        │   ├── external_storage.yml
        │   └── main.yml
        └── templates/
            ├── container-backup.service.j2
            ├── container-backup.sh.j2
            ├── container-backup.timer.j2
            └── fstab.j2
```

---

## What the cloud-init bootstrap does

The files in the `cloud-init/` folder are copied onto the boot partition of the SD card or USB boot media before the Pi is powered on.

The current bootstrap config does these things:

- sets the timezone to `Europe/Berlin`
- configures locale and keyboard layout
- sets the hostname to a value based on the Pi serial number
- creates the `automation` user with an SSH key
- enables SSH in the boot partition
- runs initial setup commands at first boot
- installs a minimal set of packages

The boot-time script is:

```bash
cd cloud-init/
./apply-user-data-to-sd-card.sh
```

Leave `NETWORK_FILE` unset to use the default network behavior, or set it to a matching example before running the script to install a static network configuration:

```bash
NETWORK_FILE=network-config-pi01 ./apply-user-data-to-sd-card.sh
```

For Ubuntu, the script automatically selects the `-ubuntu` user-data file and, when `NETWORK_FILE` is set, the corresponding `-ubuntu` network configuration file.

This script detects whether the card is using a Raspberry Pi OS layout (`/Volumes/bootfs`) or an Ubuntu layout (`/Volumes/system-boot`) and copies the matching cloud-init files into place. It also injects `cloud-init=sources:NoCloud` for Raspberry Pi OS when needed.

---

## Flashing and preparing the OS image

### Method 1: direct image write on macOS with dd (recommended)

This is the primary method for this repo. It works well when you want to image the card directly from a local `.img` file on a Mac and then inject the cloud-init seed files afterward.

```bash
diskutil list
sudo diskutil unmountDisk /dev/diskN
sudo dd if=/path/to/your-image.img of=/dev/rdiskN bs=1m
```

Replace `N` with the target disk number, such as `disk4` or `disk6`.

Important: do not eject the card after writing the image. The boot partition must still be mounted so the script can copy the cloud-init files. Re-insert or remount the media if needed, then run:

```bash
cd cloud-init/
./apply-user-data-to-sd-card.sh
sync
```

The script detects the active boot mount, writes `user-data` and the matching network config to the correct partition, and then ejects the full removable disk rather than only the partition. If the volume is not mounted or the script exits early, eject the card manually with the device path instead:

```bash
diskutil eject /dev/diskN # Only if previous script did not say "Disk xxx ejected"
```

Replace `N` with the actual SD card or SSD disk number, such as `disk4` or `disk6`.

### Method 2: Raspberry Pi Imager (secondary option)

If you prefer to use Raspberry Pi Imager, keep the OS installation as stock as possible and do not set the user/password in the imaging wizard. After the image is written, mount the boot partition and run:

```bash
cd cloud-init/
./apply-user-data-to-sd-card.sh
```

This is a good alternative, but the direct `dd` workflow is the first-class method described here.
---

## Booting the Pi

The setup in this repo assumes a consistent lab layout and a matching SSH key. Before booting a node, verify the following values are still correct for your environment:

- the correct static IP in the chosen network config file
- the correct wired interface name for the target OS
- the `automation` user SSH public key in the cloud-init file
- the matching private key path in the inventory

After the prepared card is inserted into the Pi and powered on:

- the Pi will boot with cloud-init enabled
- the hostname is generated from the serial number
- the SSH key is installed for the `automation` user
- the box will be ready for Ansible orchestration over SSH

Example SSH connection:

```bash
ssh automation@192.168.1.4
```

The inventory file contains nodes. Update the host address and SSH key path for your environment:

```ini
[rpi_nodes]
node1 ansible_host=192.168.1.4

[all:vars]
ansible_user=automation
ansible_ssh_private_key_file=~/.ssh/id_ed25519
```

---

## Running the Ansible playbook

The project expects a working Ansible connection to the Pi nodes and a valid SSH key. Start the playbook with:

```bash
ansible-playbook -i inventory main.yml --ask-vault-pass
```

This playbook executes the following roles in order:

1. `common` — applies firmware/boot tuning, SSH hardening, common packages, and shell aliases.
2. `storage` — configures RAM disks (`tmpfs`), mounts the external Btrfs subvolumes, enables monthly Btrfs scrubs, and sets up daily snapshot backups.
3. `firewall` — optionally enables UFW and restricts inbound traffic to SSH when `enable_ufw_firewall: true` (disabled by default).
4. `container-system` — installs rootful Podman, configures SSD-backed temporary extraction (`TMPDIR`), sets up `/root/.ssh` for GitHub access, creates `/etc/containers/systemd`, and enables `podman-auto-update.timer`.
5. `gitops` — deploys `/etc/podman-gitops.yml` and runs a systemd timer (`podman-gitops.timer`) to sync repositories and deploy Quadlet units.

### Storage configuration

External storage is enabled by default with `enable_external_storage: true`. The role expects a separate, already-formatted Btrfs filesystem labeled `data`. It does not partition or format disks. Prepare the volume on a Linux system before running Ansible, or adjust `storage_label` and `storage_mount_path` in `group_vars/all.yml`.

Example preparation for a **dedicated, empty disk** (replace `/dev/sdX` and `/dev/sdX1` with your actual device paths):

```bash
sudo apt update && sudo apt -y install btrfs-progs
lsblk -f
DISK=/dev/sdX
PARTITION=/dev/sdX1
sudo parted "\$DISK" --script mklabel gpt mkpart primary btrfs 1MiB 100%
sudo mkfs.btrfs -f -L data "\$PARTITION"
lsblk -f
```

When external storage is enabled, Ansible creates three top-level Btrfs subvolumes (`@storage`, `@containers`, and `@backup`) on `LABEL=data` and mounts them alongside RAM-backed `tmpfs` directories to minimize SD card wear:

| Mount Point | Source | Purpose |
| --- | --- | --- |
| `/mnt/btrfs_root` | `LABEL=data` (`subvolid=5`) | Top-level Btrfs pool for administrative tasks |
| `/mnt/storage` | `LABEL=data` (`subvol=@storage`) | Persistent `app-data` and `gitops` repositories |
| `/mnt/backup` | `LABEL=data` (`subvol=@backup`) | Read-only Btrfs snapshots, `latest_mirror`, and `.tar.gz` archives |
| `/var/lib/containers` | `LABEL=data` (`subvol=@containers`) | Rootful Podman images, overlay layers, and `/var/lib/containers/tmp` |
| `/tmp` | `tmpfs` (`1G`) | Volatile general scratch space in RAM |
| `/var/tmp` | `tmpfs` (`256M`) | Persistent-across-reboot temp path moved to RAM |
| `/var/log` | `tmpfs` (`256M`) | System logs and `systemd-journald` (`150M` cap) in RAM |

The `storage` role also disables swap (`swapoff -a` and `dphys-swapfile`), schedules a monthly `btrfs-scrub.timer`, and runs a daily `container-backup.timer` that creates atomic read-only snapshots of `@storage` inside `/mnt/storage/backup/snapshots` alongside compressed `.tar.gz` archives.

### Rootful Podman Quadlets & GitOps

Instead of `podman-compose` or rootless user namespaces, workloads run as **rootful systemd Quadlets** managed natively through `/etc/containers/systemd/`:

- `container-system` installs `podman`, `podman-docker`, and `rsync`, sets `TMPDIR=/var/lib/containers/tmp` in `/etc/containers/containers.conf` so large image pulls unpack on the SSD instead of RAM, and enables `podman-auto-update.timer` for containers with `AutoUpdate=registry`.
- `gitops` clones and polls the repositories listed in `roles/gitops/files/podman-gitops.yml` every `5min` (configurable via `podman_gitops_interval`).
- For each enabled stack, `podman-gitops-sync.sh` builds a local image (`localhost/<name>:latest`) if a `Containerfile`/`Dockerfile` changed, copies `.container` (and `.network`/`.volume`/`.pod`) files into `/etc/containers/systemd/<name>/`, runs `systemctl daemon-reload`, and starts or restarts the generated `<name>.service` unit.

### Ansible prerequisites

`main.yml` references `group_vars/vault.yml` (not committed to this repository) containing `vault_container_ssh_key` for private GitHub repository access. Create or encrypt `group_vars/vault.yml` with `ansible-vault` before running the playbook, and ensure the `ansible.posix` and `community.general` collections are installed on your Ansible controller:

```bash
ansible-galaxy collection install ansible.posix community.general
```

### Per-container rootless isolation (`UserNS=auto`) and hardening

Although Podman and systemd manage units centrally from `/etc/containers/systemd/`, each `.container` file can independently choose whether it runs with host-level root privileges or inside an isolated, unprivileged user namespace:

- **`UserNS=host`** — maps container UID `0` directly to host `root`. Use this only for workloads that require direct USB serial hardware passthrough (`AddDevice=`) or low-level host network capabilities (`NET_ADMIN` / `NET_RAW`), such as Home Assistant.
- **`UserNS=auto`** — automatically allocates a unique, unprivileged host UID/GID range (`2147483647+`, configured via `/etc/subuid` and `/etc/subgid` in the `container-system` role). Even though the process runs as `root` inside the container, it executes as an unprivileged numeric UID on the Raspberry Pi host and cannot access host files or other containers' volumes.

Appending `:U` to `Volume=` mounts (for example, `Volume=/mnt/storage/app-data/go-notify:/app/log:U`) instructs Podman to automatically update the host directory's UID/GID ownership on startup, making switching between `UserNS=host` and `UserNS=auto` a single-line change.

#### Recommended hardening template for standalone services

For self-contained workloads (such as compiled Go binaries) that do not need host hardware access or runtime package installation, combine `UserNS=auto` with a read-only root filesystem, capability dropping, and cgroup memory limits:

```ini
[Unit]
Description=Example Hardened Service
After=network-online.target
Wants=network-online.target

[Container]
Image=localhost/example-service:latest
ContainerName=example-service
PublishPort=8080:8080
Environment=TZ=Europe/Berlin

# Run inside an isolated, unprivileged host UID/GID namespace
UserNS=auto

# Prevent privilege escalation and drop all Linux capabilities
NoNewPrivileges=true
DropCapability=ALL

# Lock the container root filesystem to read-only (only /app/log and /tmp are writable)
ReadOnly=true
Tmpfs=/tmp:rw,noexec,nosuid,size=64M

# Automatically map host directory ownership to the container's UserNS UID
Volume=/mnt/storage/app-data/example-service:/app/log:U

LogDriver=journald

[Service]
Restart=always
RestartSec=10
MemoryMax=256M

[Install]
WantedBy=multi-user.target
```

You can verify at runtime that a container is running under an unprivileged host UID with:
```bash
podman top <container-name> user huser
```

Or for all containers:
```bash
for c in $(sudo podman ps -q); do echo "=== $(sudo podman inspect --format '{{.Name}}' "$c") ==="; sudo podman top "$c" user huser | head -n 2; done
```

---

## Typical flow

1. Format the external SSD as Btrfs with label `data`.
2. Prepare the OS image and copy the cloud-init bootstrap files onto the boot partition.
3. Insert the media into the Pi and power it on.
4. Verify SSH access as the `automation` user (`ssh automation@192.168.1.4`).
5. Run the Ansible playbook (`ansible-playbook -i inventory main.yml --ask-vault-pass`) to harden the OS, mount Btrfs subvolumes, and start the rootful Quadlet GitOps pipeline.
