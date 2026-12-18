# BD2 Patcher

<img src="docs/icon-1024.png" alt="BD2 Patcher icon" width="128" align="right">

**Patches the iOS App Store version of Brown Dust II on-device to force a specific asset version.**

BD2 Patcher is an on-device, data-only patcher for the App Store release of
Brown Dust II. It changes one local SQLite policy table so `CensorshipManager`
selects the **V3 / R18** resource variants (for example `motion_v3` instead of
`motion`). It does not modify the game binary, install a dylib, hook a process,
or require a jailbreak.

![BD2 Patcher](docs/bd2-patcher.png)

> Unofficial fan project. Not affiliated with NEOWIZ or GAMF. No game assets are
> included in this repository. Use at your own risk.

## Download

The current **unsigned IPA** is attached to the GitHub Releases page:

- [`BD2Patcher-1.0.1-unsigned.ipa`](../../releases/latest)

It is intentionally **unsigned** and contains no certificate or provisioning
profile. Sign it yourself with **SideStore**, **Sideloadly**, AltStore, or your
own Apple development certificate before installing. The repository does not
distribute signing certificates or profiles.

You can also build it locally — see [Building](#building).

## Usage

1. Open Brown Dust II once after installing or updating it so that it has
   downloaded its current GameData. Then force-quit the game.
2. Open **BD2 Patcher** and tap **Patch BD2**.
3. Wait for `SUCCESS — V3/R18 policy installed` (or `already V3/R18 — nothing
   to write`).
4. Open Brown Dust II.

After a game update, the GameData download may replace the database. Open BD2
once, quit it, run BD2 Patcher again, then launch BD2.

The patcher only changes the App Store (`marketType = 1`) policy row. It writes
nothing to the game until it has found the current database, decrypted it,
verified the row, written the new row and passed `PRAGMA integrity_check`.
Before writing, it stores the original encrypted database in the app's
`Documents/backups/bd2patcher-<timestamp>/common-original.enc`.

Requirements that applied to the tested device:

- iOS 27.2.1, iPhone19,4
- Brown Dust II App Store **2.41.13**
- hotd0g's sandbox escape (the project sets a deployment target of iOS 17.0;
  upstream hotd0g advertises iOS 15.0–27.3 RC)
- The built app must be signed for your device by you (SideStore/Sideloadly/Xcode)

No preference writes are performed. In particular
`censorship_skip_flag_key` is **not** touched: setting it to 0 or 1 made no
visible difference in our test once the DB patch was applied. The separate
`CensorCloud` asset path is also not modified by this patcher.

## What actually changes

The game ships multiple versions of several resources. `CensorshipManager`
chooses among them using a row from **`ResourceVersionPolicyTable`**, which is
stored in a SQLite database named `common` (on disk: `common_v1`).

In the tested build, the App Store row is `id = 1`:

| protobuf field | meaning | before | after |
|---|---|---:|---:|
| 1 | `Id` | 1 | 1 |
| 3 | `MarketType` | 1 (AppStore) | 1 (AppStore) |
| 4 | `ResourceVersion` | 0 | **2 (V3)** |
| 5 | `VoiceVersion` | 0 | **1 (R18)** |

The row's protobuf blob therefore goes from `08 01 18 01` to
`08 01 18 01 20 02 28 01`. `CensorshipManager.LoadVersion` copies the resource
and voice fields into its runtime state. The resource-version postfix selects
the V3 resources — for example the `motion` / `motion_v2` / `motion_v3` family
of Spine animations. `ResourceVersion = 0` is the default (V1) variant.

The patch is a **resource selection switch**, not new artwork. The censored and
uncensored variants already exist in the downloaded game data.

For completeness, `ResourceVersionPolicyTable` field numbers are:
1 `Id`, 2 `IsVoiceActorNameTextDisable`, 3 `MarketType`, 4 `ResourceVersion`,
5 `VoiceVersion`. The observed `MarketType` enum is `1 AppStore`, `2 PlayStore`,
`3 OneStore`, `4 Windows`, `5 Steam`, `6 WindowsSelfPublished`,
`7 WindowsSelfPublished2`.

## Technical notes

### Finding the database

- The game's GameData directory is
  `Documents/Data/t` under the game's Data container.
- Database files there have 40-character uppercase SHA-1 names:
  `SHA1("common_v1") = 9F251C63BC72551C681EE75D328FA090D56E444B` in the
  tested build (111,140,864 bytes).
- `NetworkManager.GetPachedGameDataPath` produces the `Data/t` path, and the
  DB name `common` gets the `_v1` suffix before being hashed. The suffix is
  part of the naming, so BD2 Patcher looks for `common_v0`…`common_v999`
  rather than hardcoding this one file.
- iOS 27 did not let the helper read the container-manager metadata plist,
  so the patcher locates the Data container by scanning the 313 Data
  containers for `Documents/Data/t/.gamedata_filelist` and/or
  `Library/Preferences/com.neowizgames.game.browndust2ios.plist`.

### Database encryption

The database is not a stock SQLCipher file, even though it is SQLCipher-like.
The working scheme is **AES-256-CBC applied independently to every SQLite
page**:

```text
password = UPPERCASE_HEX(SHA1("spdhdnlwmrpavmtm"))
         = 67E939EAAE0F44ED3C1091B176A32F5CDC6D3E49

key      = PBKDF2-HMAC-SHA1(password, salt = "SQLite format 3\0",
                            iterations = 2010, dkLen = 32)
         = ec7f4a96b37fabb1748703a20bf39ba42212ddf8bfe8055316d8d6705cbb8c38

cipher   = AES-256-CBC, no padding, IV = "SQLite format 3\0"
unit     = one SQLite page (4096 bytes in 2.41.13)
```

This differs from stock SQLCipher in several ways: the KDF salt is the literal
SQLite magic rather than the file's first 16 bytes, the IV is fixed, the
iteration count is 2010, and there is no per-page HMAC/random nonce. That also
explains why identical encrypted 4 KiB pages can appear at different offsets.
After decrypting the first page, the normal `SQLite format 3\0` header appears.

The tested file has 27,134 × 4096-byte pages. The patcher detects the page size
from the decrypted first page rather than relying on 4096 forever.

### Patching and verification

1. Derive the key, decrypt page by page into a temporary SQLite file.
2. Open the temporary DB with SQLite.
3. Read `ResourceVersionPolicyTable`, parse each `ProtoBuf` blob, and select the
   row whose protobuf field 3 (`marketType`) equals 1 (App Store). Fall back to
   row id 1 if needed.
4. Replace protobuf fields 4 and 5 while preserving all other fields byte for
   byte. This keeps unknown fields intact if a later version adds one.
5. `UPDATE ResourceVersionPolicyTable SET ProtoBuf=? WHERE id=?` with a bound
   blob. Read the row back and verify `ResourceVersion == 2` and
   `VoiceVersion == 1`.
6. Run `PRAGMA integrity_check` and require `ok`.
7. Re-encrypt every page, write a sibling `.new` file, then replace the original
   with a same-volume rename.
8. Keep the original at
   `Documents/backups/bd2patcher-<timestamp>/common-original.enc` in BD2
   Patcher's own container.

The encrypted file hash is not a stable check across SQLite versions/platforms;
the patcher therefore verifies by decrypting, reading the row back, and
integrity-checking the resulting SQLite database. In the tested build the
logical change was verified as `oldResourceVersion=0, oldVoiceVersion=0` →
`verifiedV3R18=true`, `integrity=ok`.

If the cipher, page layout, table name, or protobuf field numbers change in a
later game build, the patcher aborts before writing rather than guessing. A
game update is expected to replace the GameData file, so the patch has to be
re-applied after an update.

### Notes about scope

- The game binary is never touched; this is a SQLite data patch.
- No preference file or `cfprefsd` cache is modified.
- The separate `CensorCloud` overlay feature is outside this patch.
- The code contains exploratory probe/analysis functions from development; the
  user-facing flow is the single **Patch BD2** button.

## Building

### Build an unsigned IPA

Requirements: macOS, Xcode with the iOS SDK.

```bash
git clone https://github.com/HariboApfel/BD2-Patcher.git
cd BD2-Patcher
./scripts/build-unsigned.sh
```

The script builds the Release configuration with signing disabled, removes any
signature and provisioning profile, and writes:

```text
dist/BD2Patcher-1.0.1-unsigned.ipa
```

Sign that IPA with SideStore, Sideloadly, AltStore, or your own certificate to
install it on a device.

### Build and sign from Xcode for your own device

1. Open `hotd0g.xcodeproj` and select the `hotd0g` target.
2. Under **Signing & Capabilities**, choose your Team and a bundle identifier
   unique to you if needed.
3. Select your iPhone (Developer Mode enabled) and Run.

The display name is **BD2 Patcher**. The Xcode target/scheme is still named
`hotd0g` because it is derived from the upstream hotd0g project.

## Repository layout

- `hotd0g/` — Swift/Objective-C source and the patcher UI
- `hotd0g.xcodeproj` — Xcode project
- `scripts/build-unsigned.sh` — local unsigned IPA build
- `docs/` — README screenshot
- `docs/icon-1024.png` — original BD2 Patcher icon artwork
- `LICENSE`, `NOTICE` — GPL v3 + upstream attribution

## Credits and license

- Sandbox escape and original `hotd0g` project:
  [lostfnm/hotd0g](https://github.com/lostfnm/hotd0g), Copyright (C) 2026
  Simon Münch (lostfnm).
- BD2 Patcher is licensed under the **GNU General Public License v3** (or later).
  See [LICENSE](LICENSE) and [NOTICE](NOTICE).

This project is not endorsed by or affiliated with NEOWIZ or GAMF. It contains
no Brown Dust II game assets. Use at your own risk; modifying game data may
violate the game's terms of service.
