#!/bin/zsh
# Xcode runs this before it compiles: Bloodfin's Blood code as a static library, and the toolkit's sources under a fixed path.
set -e
cd ${0:A:h}/..
export PATH=$HOME/.blood/bin:$PATH
mkdir -p ios/build
python3 ios/mpv.py
if [[ $PLATFORM_NAME == iphonesimulator ]]; then target=ios-sim-arm64; export BLOOD_IOS_SIMULATOR_SDK=$SDKROOT
else target=ios-arm64; export BLOOD_IOS_SDK=$SDKROOT; fi
[[ $CONFIGURATION == Release ]] && release=(--release)
blood build bloodfin.main $release --emit staticlib --target $target --emit-header ios/build/BloodApp.h -o ios/build/libbloodfin-$PLATFORM_NAME.a
# Xcode makes real folders where it expects the sources.
for d in ui desktop; do [[ -L ios/build/$d ]] || rm -rf ios/build/$d; done
ln -sfn ${$(echo $PWD/.blood/pkgs/*/mac/metal_mac.m):h:h} ios/build/ui
ln -sfn ${$(echo $PWD/.blood/pkgs/*/darwin/keychain_darwin.m):h:h} ios/build/desktop
