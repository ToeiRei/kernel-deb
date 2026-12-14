# Recent Vanilla Kernels for Debian Based Distributions

[![Generic badge](https://img.shields.io/badge/deb-packagecloud.io-844fec.svg)](https://packagecloud.io/debian-kernels/buster)

## Need a Newer Kernel, Fast?

Debian's solid, but sometimes you need something fresh under the hood.  This repo delivers recent vanilla Linux kernels for Debian distributions, pre-configured and ready to roll. No kernel builds, no messy deb shuffling – just get it done.

## How It Works

I start with the trusty Debian kernel configuration found in `/boot/config-*` and update it for each new kernel with `make olddefconfig` (new options take their defaults). Then `make bindeb-pkg` builds the Debian packages, and a small meta-package (`vanilla-kernel` / `vm-kernel`) pulls in the image and headers and lets your system know a reboot is due.

The kernels are built with clang/LLVM. The kernel image and all modules are signed with the kernel-deb key, so they work with Secure Boot once you enroll that key (see below).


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

1. Download `kernel-deb-signing.der` from [the certs folder](certs/) or any release.
2. Import it and choose a one-time password:
   ```bash
   sudo mokutil --import kernel-deb-signing.der
   ```
3. Reboot. The blue MOK manager screen appears: choose *Enroll MOK*, confirm and enter that password.
4. Check it after booting: `mokutil --test-key kernel-deb-signing.der` should say the key is already enrolled.

Without Secure Boot you don't need to do anything.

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
