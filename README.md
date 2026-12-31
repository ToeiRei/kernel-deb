# Recent Vanilla Kernels for Debian

Recent, unpatched Linux kernels from kernel.org as Debian packages, for hardware that needs something newer than Debian's own kernel. For Debian 13 (trixie) and 12 (bookworm) on amd64.

**Website: https://kernel-deb.stargazer.at** has the downloads, checksums, [Secure Boot steps](https://kernel-deb.stargazer.at/secure-boot/) and [FAQ](https://kernel-deb.stargazer.at/faq/).

## Installation

```bash
curl -fsSL https://packagecloud.io/install/repositories/debian-kernels/buster/script.deb.sh | sudo bash
sudo apt update
sudo apt install vanilla-kernel   # in a virtual machine: vm-kernel
```

Install only one of the two. With Secure Boot on, enroll the signing key before you reboot.

## Signing key

The kernel image and all modules are signed. To use them with Secure Boot, download [`kernel-deb-signing.der`](certs/kernel-deb-signing.der), compare its fingerprint with the one below, and enroll it:

```bash
openssl x509 -inform DER -in kernel-deb-signing.der -noout -fingerprint -sha256
sudo mokutil --import kernel-deb-signing.der
```

| | |
|---|---|
| Subject | `O=kernel-deb, CN=toeirei kernel-deb signing key` |
| SHA-256 | `6C:43:7A:7F:9E:F1:3E:3C:CE:E4:4B:77:E6:C4:18:45:39:04:8D:6F:F2:8D:ED:49:A4:BC:0A:3F:CE:32:16:93` |
| SHA-1 (as `mokutil --list-enrolled` shows it) | `F9:3A:39:3E:F0:92:49:37:08:D2:DC:CC:38:97:35:3C:80:B1:46:05` |
| Valid until | 2036-12-11 |

If the fingerprint is different, don't enroll the key; please open an issue instead. The [website](https://kernel-deb.stargazer.at/secure-boot/) explains every step.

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
