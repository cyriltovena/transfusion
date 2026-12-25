#!/bin/sh
set -eu
mkdir "${1:?Pass a new Sparkle SDK directory}"
cd "$1"
archive=Sparkle-2.11.1.tar.xz
gh release download 2.11.1 -R sparkle-project/Sparkle -p "$archive"
echo "d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98  $archive" | shasum -a 256 -c -
tar xf "$archive"
codesign --verify --deep --strict Sparkle.framework
