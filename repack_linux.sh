#!/bin/bash
# repack_linux.sh — Gleam.app unlock, zero macOS required.
# three pieces, none of them Apple's toolchain:
#   1. clang cross-compiling for arm64-apple-ios (clang does this on any
#      host — it just needs an iOS SDK's headers+stub libs, not Xcode)
#   2. inject_dylib.py — pure Python Mach-O patch, tested against this
#      exact binary already (see bench notes)
#   3. zsign — open-source codesign replacement, builds on Linux,
#      github.com/zhlynn/zsign
#
# ONE-TIME SETUP (do this once, not per-run):
#   # iOS SDK headers+libs for the cross-compile — no Apple account needed,
#   # this is the community SDK bundle jailbreak/sideload devs use:
#   git clone --depth 1 https://github.com/theos/sdks.git
#   export IOS_SDK="$(pwd)/sdks/iPhoneOS15.5.sdk"
#
#   git clone https://github.com/zhlynn/zsign.git && cd zsign/build/linux && make
#   export ZSIGN="$(pwd)/zsign"
#
# FILL (the one value only Sam holds): a signing cert + matching
# provisioning profile. Two ways to get one:
#   a) Apple Developer Program: export a .p12 (Keychain Access on any mac
#      you have access to, or `openssl pkcs12` if you already hold the
#      cert+key) and download the .mobileprovision from developer.apple.com
#   b) free route: Sideloadly / AltServer handle a free Apple ID's 7-day
#      cert automatically — point zsign at the profile Sideloadly drops
#      in its own cache dir instead of doing this step manually at all.
set -euo pipefail

IPA_IN="Gleam__Social_Intelligence_1_7_0_ios_decrypted.ipa"
WORK="gleam_patch_work"
APP="Gleam.app"
EXE="Gleam"
DYLIB="GleamUnlock.dylib"

IOS_SDK="${IOS_SDK:?set IOS_SDK=/path/to/iPhoneOS15.5.sdk — FILL, see header comment}"
ZSIGN="${ZSIGN:?set ZSIGN=/path/to/zsign binary — FILL, see header comment}"
P12="${P12:?set P12=/path/to/cert.p12 — FILL, your signing identity}"
P12_PASS="${P12_PASS:-}"
MOBILEPROVISION="${MOBILEPROVISION:?set MOBILEPROVISION=/path/to/embedded.mobileprovision — FILL}"

rm -rf "$WORK"; mkdir "$WORK"; cd "$WORK"
unzip -q "../$IPA_IN"
cd "Payload/$APP"

echo "[*] cross-compiling GleamUnlock.dylib (arm64-apple-ios15.1, no Xcode)"
clang -dynamiclib -arch arm64 \
  -target arm64-apple-ios15.1 \
  -isysroot "$IOS_SDK" \
  -framework Foundation -framework UIKit \
  ../../../GleamUnlock.m -o "$DYLIB"

cp "$EXE" "${EXE}.orig"
echo "[*] injecting LC_LOAD_DYLIB (pure Python, no macOS Mach-O tools)"
python3 ../../../inject_dylib.py "$EXE" "@executable_path/$DYLIB"
mv "${EXE}.patched" "$EXE"

cd ../..   # back to $WORK
echo "[*] signing dylib + binary + whole app tree with zsign"
"$ZSIGN" -k "$P12" -p "$P12_PASS" -m "$MOBILEPROVISION" \
  -o "../Gleam_unlocked.ipa" \
  -z "$DYLIB" \
  "Payload" 2>&1 | tail -20 || \
"$ZSIGN" -k "$P12" -p "$P12_PASS" -m "$MOBILEPROVISION" \
  -o "../Gleam_unlocked.ipa" \
  "Payload"
# zsign re-zips the signed Payload/ into an .ipa itself when -o ends in
# .ipa — if your zsign build is old enough not to, fall back:
#   cd Payload && zip -qr ../../Gleam_unlocked.ipa . && cd ..

cd ..
echo "[+] Gleam_unlocked.ipa ready — install with Sideloadly (works on"
echo "    Windows and Linux, no Mac) pointed at the SAME cert/profile."
