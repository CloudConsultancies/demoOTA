# Fleet Wi-Fi and flashing the SD card

Every device of the demo fleet joins **one Wi-Fi network** when it starts,
with no step after flashing. The network's name and key are not in the
image: CI writes them into the **data partition of the SD card image**
(#45). The RAUC bundles hold only the rootfs, so they never carry the
credentials, and the Wi-Fi config survives every update and rollback.

The image stays the same for the whole fleet. The Wi-Fi is the same for
every device, so it is not device-specific. Device identity is not in the
image either: each device creates it on first boot
([README, Device identity](../README.md#device-identity-fleet-provisioning-by-claim)).

## Setting the Wi-Fi (once)

Prepare a file outside the repository, by default `~/demo-ota-wifi.env`:

```sh
WIFI_SSID=<network name>
WIFI_PASSWORD=<passphrase>
WIFI_COUNTRY=DE
```

One `KEY=value` per line, no quotes: the value is everything after the
first `=`, spaces included. `WIFI_COUNTRY` is optional. Lines starting
with `#` are skipped. Then:

```sh
chmod 600 ~/demo-ota-wifi.env
make wifi-github-secrets          # or WIFI_FILE=<path> make wifi-github-secrets
rm ~/demo-ota-wifi.env
```

The file is read as text, never run, and checked first: both values set,
the passphrase 8 to 63 characters, the country two capital letters. A
file inside the repository is refused, so it can't be committed. The
target stores:

| Name | Kind | What |
|---|---|---|
| `WIFI_SSID` | secret | network name |
| `WIFI_PASSWORD` | secret | WPA2 passphrase, 8 to 63 characters |
| `WIFI_COUNTRY` | variable | regulatory domain, e.g. `DE` (the build uses `DE` if it is not set) |

The values go to `gh` on stdin, never on a command line. Without the two
secrets the Build workflow fails at its first step (`make sdcard-data-check`),
before it starts a builder, instead of producing a card without Wi-Fi.
The same step checks the fleet's provisioning claim, which goes into the
card the same way ([docs/provisioning.md](provisioning.md)).

## How the Wi-Fi gets into the card

1. The builder (EC2) builds the image and uploads the SD card image
   **without Wi-Fi** as
   `green/no-wifi/demo-ota-rpi4-green-sdcard-NO-WIFI_<stamp>.wic.xz` and
   `.wic.bmap`. Only the green image variant has an SD card image; blue
   and red are updates only ([yocto/README.md](../yocto/README.md#image-variants)).
   The builder never sees the credentials. It checks that the rootfs has
   no `ssid=` or `psk=` in `/etc` and nothing in `/data`.
2. The build job on the GitHub runner, for main and branch builds:
   1. `make sdcard-fetch` downloads that card and its block map and checks
      their hashes against the build-info file.
   2. `make sdcard-data` unpacks the card with `bmaptool`, derives the key
      from the passphrase as `wpa_passphrase` does (PBKDF2-HMAC-SHA1,
      salted with the network name) and writes
      `/data/network/wpa_supplicant-wlan0.conf` into partition 4 with
      `debugfs`: owner root, mode `0600`, holding the network name (hex),
      the derived key (PSK) and the country, not the passphrase. In the
      same pass it writes the fleet's claim into `/data/fleet/`
      ([docs/provisioning.md](provisioning.md#how-the-claim-gets-into-the-card)).
      It then checks that:
      - the file is there with that content, owner and mode, and
        `e2fsck` finds the data partition clean;
      - the key is in partition 4 and not in partitions 1 to 3 (boot and
        both rootfs slots);
      - the key is not in the rootfs of green's bundle.

      It then makes a **new block map** with `bmaptool create` and
      compresses the card with `xz`. A last `bmaptool copy` of the result checks
      that the new map matches it and that the file is among the blocks it
      copies.
   3. `make sdcard-upload` uploads
      `green/demo-ota-rpi4-green-sdcard_<stamp>.wic.xz` and `.wic.bmap`,
      adds them to green's build-info file (hash, the card it was written
      into, under `sdcard_data` the country and the fleet values; no
      credentials) and deletes the copy without Wi-Fi.

The new block map matters. In the builder's card the data partition is
empty, so its map doesn't list the blocks the config now uses, and
`bmaptool` would skip the file without a warning.

The key never appears in a log: GitHub masks the two secrets, and the
script masks the derived key (`::add-mask::`) before it uses it.

## On the device

The image ([demo-ota-wifi](../yocto/meta-demo-ota/recipes-connectivity/demo-ota-wifi/demo-ota-wifi.bb))
holds wpa_supplicant, the regulatory database and the Pi 4's Wi-Fi
firmware, and:

- `demo-ota-wifi.service`: runs `wpa_supplicant` on `wlan0` with
  `/data/network/wpa_supplicant-wlan0.conf`. Without that file it doesn't
  start, and Ethernet works as before.
- `25-wlan0.network`: systemd-networkd gets an address on `wlan0` by DHCP.
  When both are connected, Ethernet's route is preferred.

To check on the Pi (serial console or Ethernet):

```sh
systemctl status demo-ota-wifi
networkctl status wlan0
wpa_cli -i wlan0 status
```

Updates don't touch it: a bundle replaces the inactive rootfs slot only.
A red image reads the same `/data`, but nothing in the image writes
`/data/network/`, so a broken image can't damage the config the fallback
slot needs.

## Flashing

Flash green's card, `demo-ota-rpi4-green-sdcard_<stamp>.wic.xz`, with
`bmaptool` on Linux or Raspberry Pi Imager on Windows, as described in
[yocto/README.md, Flashing green](../yocto/README.md#flashing-green), to a
microSD card or a USB drive: the same image boots from both
([docs/boot-media.md](boot-media.md)).

On the first boot the data partition grows to fill the card or drive. The Pi then
joins the Wi-Fi, and the web app is reachable at `http://<address>/`. Read
the address from the router's DHCP leases. The devices all share one
hostname, so they can't be reached by name.

## Changing the Wi-Fi

1. `make wifi-github-secrets` with a file holding the new values, then
   delete the file.
2. Start a new build (Build workflow).
3. Reflash every device with the new card.

There is no other way: a RAUC update never changes the data partition,
and cards flashed earlier keep the old network. Reflashing also resets the
data partition, and with it the device's identity: the device provisions
again on its first boot ([docs/provisioning.md](provisioning.md#re-flashing-a-device)).

## Security

- The passphrase is in GitHub secrets only. It is not in the repo, the
  image, the build-info file or the SBOM, which describes the rootfs.
- The derived key is in the SD card images in the private artifacts
  bucket. That key alone is enough to join the Wi-Fi. This is accepted
  for the demo. Use a network for the demo devices only.
- If the key leaks: change the passphrase on the access point, then
  follow [Changing the Wi-Fi](#changing-the-wi-fi).
