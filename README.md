# Headless Alpine Linux on Raspberry Pi 2, via cloud-init

Provisioning method for turning a blank SD card into a running, cloud-init-configured
Alpine Linux **sys-disk** install on a Raspberry Pi 2 (armv7), entirely headless, over
ethernet, with no HTTP/metadata infrastructure - cloud-init is seeded from files placed
on the SD card itself.

Mechanism, in one sentence: Alpine's `headless-bootstrap` apkovl overlay
(https://github.com/macmpi/alpine-linux-headless-bootstrap) gets DHCP+SSH up on first
boot with nothing installed yet; its `unattended.sh` hook then runs `setup-alpine -m sys`
to do a normal disk install, installs `cloud-init` into that new install via chroot, seeds
it from local files copied off the SD card, and reboots - cloud-init then does all actual
system configuration (hostname, users, network, etc.) on that first real boot.

This was validated end-to-end on an x86_64 KVM/libvirt VM standing in for the Pi (same
apkovl + unattended.sh + cloud-init mechanism; only the RPi-specific bootloader/cmdline.txt
step is Pi-only and could not be exercised on x86 - see "What's verified" below).

## Files in this directory

- `sdcard-files/` - copy the entire contents of this directory to the root of the SD
  card's boot partition, alongside the extracted Alpine image. This is the "list of
  files to put on the SD card" for every new install.
- `README.md` - this file.

### `sdcard-files/` contents and what each one is for

| File | Required? | Purpose |
|---|---|---|
| `headless.apkovl.tar.gz` | yes | Alpine headless-bootstrap overlay - brings up DHCP + a temporary root SSH server on first boot, before anything is installed. |
| `unattended.sh` | yes | Runs automatically once ALHB's bootstrap SSH window closes. Does the `setup-alpine -m sys` disk install, installs+seeds cloud-init, reboots. |
| `authorized_keys` | strongly recommended | Your SSH public key(s), one per line. Used for the **temporary bootstrap** root SSH session (before install). Without this, ALHB opens completely unauthenticated root SSH during that window - see Security notes. |
| `user-data` | yes (or install does nothing) | Your cloud-init config: users, packages, DNS, etc. Copied into the installed system's NoCloud seed. |
| `meta-data` | yes | Cloud-init instance-id/local-hostname - the sole source of the hostname (see below). |
| `network-config` | optional | Cloud-init network config (static IP etc). Omit for plain DHCP. |
| `kernel-opts` | optional | Extra kernel cmdline parameters (space or newline separated), e.g. cgroup options. Fed into `setup-alpine`'s `KERNELOPTS`, the officially supported way to customize `cmdline.txt`. Omit to just get `quiet`. |
| `opt-out` | recommended | Empty file. Disables ALHB's phone-home version-check/auto-update telemetry during the bootstrap window. |
| `ssh_host_ed25519_key`, `ssh_host_ed25519_key.pub`, `ssh_host_rsa_key`, `ssh_host_rsa_key.pub` | recommended | Ship these **empty** (as provided). This forces ALHB to generate fresh, unique SSH host keys for the bootstrap session instead of reusing the keypair bundled in its git repo, which is public and identical across every ALHB user worldwide. See Security notes. |

`instance-id`/`local-hostname` in `meta-data` and the user in `user-data` are per-device -
for a real fleet you'll want a small script that stamps out one `sdcard-files/` variant per
Pi (different hostname, IP, instance-id) rather than reusing one static copy for every card.

Note `user-data` deliberately has no `hostname:` field: cloud-init's hostname module falls
back to `local-hostname` from `meta-data` when user-data doesn't set one, so setting it in
both places would just be two sources of truth for the same value (verified: with only
`meta-data`'s `local-hostname` set, `hostname`, `/etc/hostname`, and `/etc/hosts` all come
out correct). Change the hostname in `meta-data` only.

## Provisioning a new Pi 2, step by step

1. **Download the Alpine RPi image** (armv7 - Pi 2 is 32-bit only):
   ```
   curl -LO https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/armv7/alpine-rpi-3.23.5-armv7.tar.gz
   curl -LO https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/armv7/alpine-rpi-3.23.5-armv7.tar.gz.sha256
   sha256sum -c alpine-rpi-3.23.5-armv7.tar.gz.sha256
   ```
   Note this is a `.tar.gz` of boot-partition files, **not** a `dd`-able disk image - the
   Raspberry Pi's firmware boots directly off a FAT32 partition containing these files;
   there's no separate root filesystem shipped (the tarball boots into a RAM-based live
   system, same idea as the diskless ISO used on x86).

2. **Partition and format the SD card** as a single FAT32 partition (an MBR partition
   table with one big FAT32 partition is what the Pi's boot ROM expects):
   ```
   sudo parted -s /dev/sdX mklabel msdos mkpart primary fat32 1MiB 100%
   sudo mkfs.vfat -F 32 -n ALPINEPI /dev/sdX1
   ```

3. **Extract the tarball and copy the provisioning files** onto that partition:
   ```
   sudo mount /dev/sdX1 /mnt
   sudo tar -xzf alpine-rpi-3.23.5-armv7.tar.gz -C /mnt
   sudo cp ~/alpine-headless/sdcard-files/* /mnt/
   sudo umount /mnt
   ```

4. **Customize `user-data`/`meta-data`/`network-config`/`kernel-opts`/`authorized_keys`**
   for this specific device before or after copying (edit directly on the mounted
   partition, or edit the source files first) - see "Generating your own values" below.

5. **Insert the SD card into the Pi 2, connect ethernet, power on.** No monitor/keyboard
   needed. Optionally watch progress: find the DHCP lease (router/`nmap`/`arp`), then
   `ssh root@<ip>` using your `authorized_keys` private key during the bootstrap window,
   and `tail -f /tmp/alhb.log`. The Pi installs itself to the SD card (sys-disk mode),
   installs and seeds cloud-init, and reboots on its own - no interaction required.

6. **After reboot**, cloud-init applies `user-data` on that first boot of the installed
   system. Log in as the user you defined (root is locked by `unattended.sh`):
   ```
   ssh <your-user>@<ip-from-user-data-or-dhcp>
   ```

## Iterating without pulling the SD card

Once a Pi is up, both of these can be done entirely over SSH from the already-running
system - no need to remove the card and use another computer:

- **Changed `user-data` only** (no `unattended.sh` change): edit
  `/var/lib/cloud/seed/nocloud/user-data` directly on the device, then either
  `doas cloud-init clean --logs && doas reboot`, or re-run the stages without rebooting:
  `doas sh -c 'cloud-init init --local && cloud-init init && cloud-init modules --mode=config && cloud-init modules --mode=final'`.
- **Changed `unattended.sh` (or anything else in `sdcard-files/`)**: `setup-alpine` only
  re-triggers when the system boots *without* a `root=` in `cmdline.txt` - that's what
  makes it fall back to the diskless/apkovl bootstrap instead of mounting the installed
  disk (this is documented upstream ALHB behavior, not something specific to this fork).
  So: `scp` the updated files onto `/boot` on the running Pi (already the FAT32
  partition), `doas vi /boot/cmdline.txt` and remove the `root=UUID=...` portion, then
  `doas reboot`. ALHB and the updated `unattended.sh` run again, re-installing from
  scratch and writing a fresh `cmdline.txt` (with a new `root=`) automatically at the
  end.

## Generating your own values

- **Password hash** for a `users:` entry's `passwd:` field:
  ```
  openssl passwd -6 'your-password-here'
  ```
  Remember to also set `lock_passwd: false` on that user, or cloud-init will set the
  hash but leave the account locked (password login won't work, only the SSH key will).

- **SSH keypair** for `authorized_keys` (bootstrap) and `ssh_authorized_keys` (cloud-init
  user) - reuse your normal key, or generate a dedicated one:
  ```
  ssh-keygen -t ed25519 -f pi_deploy_key
  ```

- **Static IP**: edit `network-config` (cloud-init network v2 format), e.g.:
  ```yaml
  version: 2
  ethernets:
    eth0:
      addresses:
        - 192.168.1.50/24
      routes:
        - to: 0.0.0.0/0
          via: 192.168.1.1
  ```
  (Use `to: 0.0.0.0/0`, not netplan's `to: default` shorthand - untested against
  cloud-init's parser and not worth the risk when the explicit CIDR is unambiguous and
  confirmed working.)

- **Nameserver / search domain**: set these in `user-data`'s `resolv_conf:` block, not in
  `network-config`. A `nameservers:` stanza under `network-config` is deliberately not
  shipped here - Alpine's `ifupdown-ng` has no `resolvconf` integration, so anything set
  there only half-applies (see "Alpine + cloud-init gotchas"), and `resolv_conf:` in
  `user-data` fully replaces it (verified: dropping `network-config`'s `nameservers:`
  entirely still produces a correct `/etc/resolv.conf`, both nameservers and search domain,
  from `resolv_conf:` alone):
  ```yaml
  manage_resolv_conf: true
  resolv_conf:
    nameservers: ['192.168.1.1', '1.1.1.1']
    searchdomains: ['your.domain']
  ```

  v1 works identically here and was the original choice, purely out of caution - Alpine's
  cloud-init distro handler hardcodes the "eni" (`/etc/network/interfaces`) renderer
  regardless of input version, and both v1 and v2 get normalized into the same internal
  representation before rendering, confirmed by re-running the full install with a v2
  config: identical resulting IP, route, and `/etc/resolv.conf`. The only difference is
  cosmetic - v2 renders the gateway as a `post-up`/`pre-down ip route` hook instead of a
  plain `gateway` line, both equally functional.

- **Extra kernel cmdline args**: put them (space or newline separated) in `kernel-opts`.
  Don't include `root=`/`modules=` yourself - `setup-alpine` generates those; `KERNELOPTS`
  is appended alongside them. Don't use this for enabling cgroups - see "Alpine +
  cloud-init gotchas" below, that's handled differently (and isn't a cmdline concern at
  all).

## Alpine + cloud-init gotchas (found by testing, not documented anywhere obvious)

None of these are bugs in `unattended.sh` - they're Alpine-specific cloud-init behavior
that the shipped `user-data` already works around. Listed here so the reasoning survives
if you rewrite `user-data` from scratch:

- **Alpine's privilege-escalation tool is `doas`, not `sudo`, and neither is installed by
  default.** cloud-init's `sudo:` user field only ever writes a `/etc/sudoers.d/<user>`
  drop-in - even with `sudo` installed via `packages:`, it's the wrong tool for an Alpine
  system. cloud-init has no built-in "doas" equivalent, so passwordless doas access is
  configured directly in doas's own format via `packages: [doas]` + a `write_files` entry
  for `/etc/doas.d/doas.conf` containing `permit nopass admin` (as shipped). Confirmed
  working: `doas whoami` returns `root` with no password prompt, and `sudo` is correctly
  absent.
- **DNS from `network-config` alone silently only half-applies.** cloud-init correctly
  renders the full `dns-nameservers`/`dns-search` lines into `/etc/network/interfaces`,
  but Alpine's `ifupdown-ng` has no `resolvconf` integration installed by default, so
  nothing ever turns those lines into `/etc/resolv.conf` - you're left with whatever a
  transient DHCP phase wrote earlier (one nameserver, no search domain), permanently.
  Fix: set `manage_resolv_conf: true` with a `resolv_conf:` block in `user-data` (as
  shipped) instead - this makes cloud-init write `/etc/resolv.conf` itself, independent of
  ifupdown-ng, and does the whole job on its own (verified: with no `nameservers:` in
  `network-config` at all, `resolv_conf:` alone still produces a fully correct
  `/etc/resolv.conf`), which is why `network-config` carries no DNS settings here.
- **`systemd-journal` isn't a real group on Alpine** (no systemd/journald at all). Adding
  a user to it doesn't error - cloud-init just silently creates a new, empty, meaningless
  group by that name. `adm` *is* a real, useful pre-existing Alpine group (log directory
  read access). The shipped `user-data` only uses `adm` for this reason.
- **`resize2fs` (needed by cloud-init's `resizefs` module) lives in `e2fsprogs-extra`,
  not the base `e2fsprogs`** that's actually installed (needed for mkfs/fsck). Without
  it, `resizefs` fails on every boot: `cloud-init status` gets stuck at `error`, and
  OpenRC prints `ERROR: cloud-init failed to start` on the console even though
  `cloud-config`/`cloud-final` (the later stages) still run and finish the rest of
  `user-data` correctly. Since `unattended.sh` already leaves `ROOT_SIZE` unset so
  `setup-alpine` gives root the whole disk at install time, there is never anything to
  resize - `resize_rootfs: false` (as shipped) disables the module outright rather than
  installing a package purely to make a no-op succeed.
- **Alpine doesn't mount any cgroup hierarchy by default** - `/etc/init.d/cgroups` exists
  (part of `openrc`) but isn't enabled in any runlevel out of the box, on any Alpine
  install, not just this one (this is documented Alpine behavior, e.g. its own Docker
  setup guide calls out `rc-update add cgroups sysinit` as a required manual step).
  Without it, `/sys/fs/cgroup` stays completely empty forever, regardless of what the
  kernel supports or what's on the cmdline. `unattended.sh` now runs
  `rc-update add cgroups sysinit` in the chroot to fix this - confirmed on x86:
  `cgroup2` mounts at `/sys/fs/cgroup` and `cgroup.controllers` lists `memory` among
  the others.

  This was found while chasing down what turned out to be a **separate, dead lead**:
  `cgroup_enable=memory cgroup_memory=1` - a very widely-repeated piece of Raspberry
  Pi/Docker community advice, and what an earlier version of this README suggested
  putting in `kernel-opts` - **is not a real kernel parameter on this kernel** (6.12).
  Checked directly against `Documentation/admin-guide/kernel-parameters.txt` and the
  kernel source for `linux-6.12.y`: neither `cgroup_enable=` nor `cgroup_memory=`
  (underscore) exist as recognized parameters at all; the current equivalent is
  `cgroup.memory=` (dot), which only takes `nokmem`/`nosocket`/`nobpf`, never `1`. Both
  tokens get silently ignored - no error, they just do nothing.

  **Confirmed on real Pi 2 hardware: the `memory` (and `hugetlb`) cgroup controller is
  genuinely, permanently unavailable on Alpine's `linux-rpi` kernel, with no fix
  available through `cmdline.txt`, `config.txt`, `unattended.sh`, or cloud-init.** Root
  cause, traced end to end:
  - `cgroup_disable=memory` shows up in the final `/proc/cmdline`, prepended ahead of
    everything `unattended.sh` writes to `cmdline.txt` (confirmed clean of it by reading
    `/boot/cmdline.txt` directly), and ahead of unmistakably hardware-detected values
    like `bcm2708_fb.fbwidth=1824` in the same block. Ruled out as coming from the
    kernel's own compiled-in default too (`CONFIG_CMDLINE` doesn't mention cgroups, and
    `CONFIG_CMDLINE_EXTEND`/`CONFIG_CMDLINE_FORCE` are both unset, so that default is
    unused whenever a bootloader cmdline exists, which it does here) - it's injected
    into the device tree's `/chosen/bootargs` dynamically, at boot, by the Pi's own
    firmware/bootloader stage, confirmed as a known, actively-discussed issue affecting
    multiple Pi models (see sources below), not something specific to this fork.
  - Normally the fix is `cgroup_enable=memory` on the cmdline - and it used to work,
    until upstream kernel 6.12 dropped support for that parameter entirely. The
    Raspberry Pi Foundation's *own* kernel fork (`github.com/raspberrypi/linux`) got a
    patch restoring it (PR #6524, landed in their 6.12.3), which is why Raspberry Pi
    OS's kernel isn't affected.
  - Alpine's `linux-rpi` is **not** built from that fork. Its `APKBUILD` shows the
    source is vanilla `cdn.kernel.org` (mainline stable) plus Alpine's own curated
    `rpi-patches` hardware-support patch set - PR #6524 was never part of either. So on
    Alpine specifically, there is currently no cmdline parameter that restores the
    memory controller once the firmware disables it.

  This is a real, unresolved gap in Alpine's kernel build for this board class - not
  fixable from the SD card side at all. Options, in order of effort: file an issue
  against `aports` asking for PR #6524 to be cherry-picked into `rpi-patches`; build a
  custom `linux-rpi` kernel with it applied yourself; or accept the limitation -
  `cpuset`/`cpu`/`io`/`pids` all work fine, only `memory` and `hugetlb` are affected.

  Sources: [raspberrypi/linux#5933](https://github.com/raspberrypi/linux/issues/5933),
  [raspberrypi/linux#6980](https://github.com/raspberrypi/linux/issues/6980),
  [Arch Linux ARM forum - linux-rpi 6.12 cgroups \[fixed\]](https://archlinuxarm.org/forum/viewtopic.php?f=23&t=17131) (describes PR #6524 and the 6.12.3 fix).

## Expected console messages (harmless, seen in testing too)

Two messages show up during a normal, successful install and are not errors:

- **`* default: not a valid runlevel`**, printed once, right after ALHB's own
  `headless_bootstrap` service starts (before `unattended.sh` even begins). This is
  upstream ALHB's own doing, not this fork's: it deliberately moves
  `/etc/runlevels/default` out of the way (`mv /etc/runlevels/default /tmp/.`) for the
  duration of its bootstrap, so normal boot services don't start competing with it. Alpine's
  own init sequence tries to enter the "default" runlevel at roughly the same moment as
  part of every normal boot, loses that race, and prints this - then ALHB restores the
  directory a few seconds later and everything proceeds normally. Purely cosmetic.
- **`Unable to activate module keys_to_console, helper tool not found at
  /usr/lib/cloud-init/write-ssh-key-fingerprints`**. Alpine's `cloud-init` apk package
  doesn't ship this optional helper binary (its only job is printing SSH host key
  fingerprints to the console at boot - a convenience feature, nothing else depends on
  it). cloud-init logs it as a warning and moves on; `cloud-init status` still reports
  `done`, not `error`, because of this alone. Left as-is rather than chasing down a
  fix for a cosmetic-only gap in Alpine's own packaging.

## What's verified vs. Pi-specific and untested

Verified end-to-end on an x86_64 KVM VM (same apkovl, same `unattended.sh`, same
cloud-init user-data/network-config, standing in for the Pi) - every item from the
original spec was individually confirmed on the installed, rebooted system:

- ALHB bootstrap: DHCP + temporary SSH come up automatically, `authorized_keys` and
  freshly-generated (non-shared) SSH host keys work.
- `unattended.sh` runs automatically, `setup-alpine -m sys` completes a real disk install
  (with `SWAP_SIZE=0`, so partition numbering is deterministic: boot=1, root=2).
- cloud-init installs from Alpine's community repo and is correctly seeded via the local
  `/var/lib/cloud/seed/nocloud` path (no HTTP datasource needed).
- cloud-init applies `user-data` on first boot, confirmed on the running system:
  `hostname` set correctly; admin user created with the given password hash usable via
  `su`/console login (`lock_passwd: false` required); `doas whoami` returns `root` with
  no password prompt, `sudo` correctly absent; group membership is exactly `adm`
  (`systemd-journal` deliberately dropped, see above); SSH key login works with no
  password; root is locked (`passwd -S root` shows `L`) and SSH rejects it
  (`disable_root: true`); static IP/gateway from `network-config` (v2 format) applied
  to `eth0` via `ip route show default`; `/etc/resolv.conf` has both nameservers and the
  search domain; `cloud-init status --long` reports `status: done` with `errors: []`
  and `rc-status default` shows all four cloud-init services `started` (no
  `ERROR: cloud-init failed to start`, see "Expected console messages" below).
- `KERNELOPTS` (from `kernel-opts`) is correctly appended to the bootloader config
  (confirmed on x86's grub/extlinux path - see below for why the RPi-specific
  `cmdline.txt` file itself couldn't be read back).
- `rc-update add cgroups sysinit` (in `unattended.sh`) results in `cgroup2` mounted at
  `/sys/fs/cgroup`, confirmed on both x86 and real Pi 2 hardware. `memory` is present
  in `cgroup.controllers` on x86 - but confirmed *absent* on real Pi 2 hardware (along
  with `hugetlb`), due to a kernel gap unrelated to this mounting fix - see "Alpine +
  cloud-init gotchas" for the full trace.

Attempted on genuine ARM + real Raspberry Pi 2B hardware emulation (QEMU's `raspi2b`
machine, the actual `alpine-rpi-3.23.5-armv7` kernel/initramfs/dtb, a real MBR+FAT32
SD card image built with the exact commands in this README, running the unmodified,
real `sdcard-files/`) specifically to answer "does cmdline.txt actually land correctly
on the FAT32 boot partition":

- **Confirmed**: the kernel correctly identifies itself as real Pi 2B hardware -
  `/proc/device-tree/model` reads `Raspberry Pi 2 Model B`, `compatible` reads
  `raspberrypi,2-model-b brcm,bcm2836`. This is exactly what `is_rpi()`'s
  `grep -q "Raspberry Pi" /proc/device-tree/model` matches on, so the RPi-specific
  `setup-disk` code path (`BOOTFS=vfat`, `BOOTLOADER=raspberrypi-bootloader`,
  `SWAP_SIZE=0`, and the `cmdline.txt`-writing bootloader function) would trigger for
  real, not just per the source-reading below.
- **Blocked**: reading back the SD card's content from inside the emulated guest hit a
  QEMU emulation bug - `mmcblk0` was detected at the correct size, but every read of
  its first blocks returned wrong (though internally consistent, not random) data across
  four different drive/device configurations tried (`-drive if=sd`, explicit
  `-device sd-card` with two different IDs, and with `cache=writeback,aio=threads`).
  This is a known-flaky area of QEMU's `sdhost-bcm2835` controller model (the controller
  `raspi2b` specifically uses) - not something fixable by flags in reasonable time, and
  unrelated to whether `unattended.sh`/`setup-alpine` themselves are correct.
- So the actual write-and-read-back of `cmdline.txt` onto the FAT32 partition remains
  verified only via direct reading of Alpine's own `alpine-conf` source
  (`setup-disk.in`, the script backing `setup-alpine`), not by execution:
  `setup_raspberrypi_bootloader()` runs `mkdir -p "$mnt"/boot; echo "root=$root
  modules=$modules $kernel_opts" > "$mnt"/boot/cmdline.txt`, where `$mnt/boot` is
  confirmed (by the same source, `supported_boot_fs()` forcing vfat-only whenever
  `is_rpi()`) to be the FAT32 partition mounted read-write at `/boot`. The vfat boot
  partition itself gets reformatted and repopulated by the `raspberrypi-bootloader` +
  `linux-rpi` apk packages during install (bootcode.bin, start.elf, config.txt,
  overlays, kernel, etc.) - nothing from the original tarball extraction needs to
  survive the install by hand.

A supervised first run on real Pi 2 hardware is the only way to close this specific gap
with full certainty before rolling out to a whole fleet - everything else in this
document has been executed and observed directly, this one piece has not.

## Security notes (carried over from reviewing upstream ALHB)

- **Always ship `authorized_keys`.** Without it, ALHB's bootstrap SSH accepts an
  unauthenticated root login during the (short) window before `unattended.sh` runs.
- **Always ship the empty `ssh_host_*_key*` placeholder files** included here. Without
  them, ALHB uses SSH host keys bundled in its own git repo, which are public and
  identical for every user of that project - anyone can MITM the bootstrap SSH session.
  Shipping empty files (as done here) forces fresh keygen instead.
- `unattended.sh` locks the root account (`passwd -l root`) on the installed system and
  cloud-init's `disable_root: true` keeps SSH from accepting root at all - the user
  defined in `user-data` is the only way in afterward.
- `user-data`/`meta-data`/`network-config` end up world-readable on the FAT32 boot
  partition and contain a password hash and your SSH public key. A hash is not the
  plaintext password, but treat the SD card accordingly (it's low-risk to lose, not
  risk-free).
