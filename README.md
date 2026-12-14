# Recent Vanilla Kernels for Debian Based Distributions

[![Generic badge](https://img.shields.io/badge/deb-packagecloud.io-844fec.svg)](https://packagecloud.io/debian-kernels/buster)

## Need a Newer Kernel, Fast?

Debian's solid, but sometimes you need something fresh under the hood.  This repo delivers recent vanilla Linux kernels for Debian distributions, pre-configured and ready to roll. No kernel builds, no messy deb shuffling – just get it done.

## How It Works

I start with the trusty Debian kernel configuration found in `/boot/config-*` and update it for each new kernel with `make olddefconfig` (new options take their defaults). Then `make bindeb-pkg` builds the Debian packages, and a small meta-package (`vanilla-kernel` / `vm-kernel`) pulls in the image and headers and lets your system know a reboot is due.

The kernels are built with Debian's gcc. The kernel image and all modules are signed with the kernel-deb key, so they work with Secure Boot once you enroll that key (see below).


## What's Included?

* **Debian Kernel:** Fresh from the source, configured using the Debian template.
* **VM Kernel:** Optimized for virtual machines with stripped drivers.

## Installation

**Debian:**

1. Add the repository:
   ```bash
   curl -s https://packagecloud.io/install/repositories/debian-kernels/buster/script.deb.sh | sudo bash
   ```
2. Install your chosen kernel: 
   ```bash
   sudo apt update
   sudo apt install <kernel-flavor>
   ```
   (Replace `<kernel-flavor>` with "vanilla-kernel" or "vm-kernel")

**Other Debian Based Distributions:**

1. Download the `.zip` files from the release page.
2. Unzip and use `dpkg -i *.deb`. (Ubuntu also works fine!)

**Non-Debian Packages:**

Try [Alien](https://sourceforge.net/projects/alien-pkg-convert/) to convert packages.

## Secure Boot

With Secure Boot on, your firmware only boots kernels signed by a key it trusts. Enroll the kernel-deb key once with shim's MOK manager, and every kernel from this repo will boot:

1. Download `kernel-deb-signing.der` from [the certs folder](certs/) or any release, and check that its fingerprint matches the one below:
   ```bash
   openssl x509 -inform DER -in kernel-deb-signing.der -noout -fingerprint -sha256
   ```
2. Import it and choose a one-time password:
   ```bash
   sudo mokutil --import kernel-deb-signing.der
   ```
3. Reboot. The blue MOK manager screen appears: choose *Enroll MOK*, confirm and enter that password.
4. Check it after booting: `mokutil --test-key kernel-deb-signing.der` should say the key is already enrolled.

Without Secure Boot you don't need to do anything.

**The kernel-deb signing key**

| | |
|---|---|
| Subject | `O=kernel-deb, CN=toeirei kernel-deb signing key` |
| SHA-256 | `6C:43:7A:7F:9E:F1:3E:3C:CE:E4:4B:77:E6:C4:18:45:39:04:8D:6F:F2:8D:ED:49:A4:BC:0A:3F:CE:32:16:93` |
| SHA-1 (as `mokutil --list-enrolled` shows it) | `F9:3A:39:3E:F0:92:49:37:08:D2:DC:CC:38:97:35:3C:80:B1:46:05` |
| Valid until | 2036-12-11 |

Every kernel image and module from this repo is signed with this key. If a download's certificate shows a different fingerprint, don't enroll it; please open an issue instead.
You can check an installed module with `modinfo -F signer <module>`, which should print `toeirei kernel-deb signing key`.

## Building It Yourself

Everything runs in Docker, from `dockerbuild/`:

```bash
make keygen    # one time: creates the signing key (back up dockerbuild/keys/!)
make           # build the vanilla + vm kernels into dockerbuild/release/
make upload    # push the last build to packagecloud
make publish   # commit the refreshed configs, tag, and create the GitHub release
make help      # everything else (doctor, bundle, prune, menuconfig, ...)
```

To build on another machine, `make bundle` packs the folder, including the secrets and the signing key, into a single tarball. Unpack it there and run `make doctor`.



## Thanks!

Huge shoutout to [packagecloud.io](https://packagecloud.io/) for hosting this repository – makes life so much easier!

<a href="https://packagecloud.io/"><img height="46" width="158" alt="Private NPM registry and Maven, RPM, DEB, PyPi and RubyGem Repository · packagecloud" src="https://packagecloud.io/images/packagecloud-badge.png" /></a>
