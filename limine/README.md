# Limine bootloader binaries

Limine replaced GRUB as the Zirconium bootloader. These are the four files
the ISO builder (`tools/mkiso.py`) and the USB writer (`create_usb.sh`) need.
They are vendored so that building a bootable image never needs the network.

| File | What it is |
|---|---|
| `limine-bios-cd.bin` | El Torito BIOS boot image: stage 1 + stage 2 for BIOS. |
| `limine-uefi-cd.bin` | El Torito UEFI boot image: a FAT image holding the EFI application. |
| `limine-bios.sys` | The BIOS stage 2, read from the boot volume by `limine-bios-cd.bin`. |
| `BOOTX64.EFI` | Standalone x86-64 UEFI loader, staged at `EFI/BOOT/BOOTX64.EFI` and passed as a Multiboot module. |

## Origin

The BIOS and El Torito images are Limine 8.7.0, built by the Alpine Linux packaging
(`limine`, `limine-cd` and `limine-sys` packages, `v3.21/community`):

    https://dl-cdn.alpinelinux.org/alpine/v3.21/community/x86_64/

`BOOTX64.EFI` comes from the official Limine 8.7.0 binary release tag
`v8.7.0-binary` at commit `aad3edd370955449717a334f0289dee10e2c5f01`.
[Release](https://github.com/Limine-Bootloader/Limine/releases/tag/v8.7.0) ·
[Tagged binary](https://github.com/Limine-Bootloader/Limine/blob/v8.7.0-binary/BOOTX64.EFI)

Upstream is [Limine](https://limine-bootloader.org). See `LICENSE` for the BSD-2-Clause license.

| File | SHA-256 |
|---|---|
| `limine-bios-cd.bin` | `2d1e99968af7f9b302638135baa96faa0ce8d4ef6b4ab1dce353795f3809c07d` |
| `limine-uefi-cd.bin` | `b9c97e5f659f3986b8084adeaf0c6d866bf382df3c75a7dd695f454f0365ad9b` |
| `limine-bios.sys` | `1e45a99c61304bcccd2799b0ca678fddcd181b84cb85cde5bd30b5bd2f6b49d8` |
| `BOOTX64.EFI` | `51ca2b20ed14bbc678a396cdfb0c1d941acbc155cabebc9bfafabe4cdae1be73` |

## Upgrading

Replace the four files with the ones from a newer Limine release and update
the checksums above. The bootloader is a separate artefact from the kernel:
the protocol between them is Multiboot 1, so a newer Limine does not require
a kernel change.
