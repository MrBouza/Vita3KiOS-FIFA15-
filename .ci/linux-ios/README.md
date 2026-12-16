# Building Hinoki on Linux

Builds the unsigned IPA on a Linux PC (or Windows with WSL2), in a container. **Experimental:** the C++ side has
been compiled this way, the Swift side, linking and the finished app have not been confirmed yet.

You need about 60 GB of free space, podman (or docker), git, and `Xcode_27.1.xip` from
[developer.apple.com/download/all](https://developer.apple.com/download/all/) (free Apple ID). Only the iOS SDK is
taken out of it. Apple's Xcode agreement covers the SDK: read it before using it on a computer that isn't a Mac.

```sh
cd .ci/linux-ios
./hinoki-linux setup                              # once: builds the container
./hinoki-linux sdk ~/Downloads/Xcode_27.1.xip     # once: takes out the iOS SDK
./hinoki-linux core ~/Downloads/Hinoki-x.y.z.ipa  # optional: the 3DS core, from any IPA built on GitHub
./hinoki-linux build                              # the IPA lands in artifacts/
```

After a change, only `build` is needed, and only what changed is compiled again. `JOBS=8 ./hinoki-linux build` uses
fewer CPU threads (and less memory). `./hinoki-linux clean` starts over but keeps the SDK and the compiler cache.

## Different from the GitHub build

- **No Siri and Shortcuts actions**: Apple's tool that lists them for iOS only runs on a Mac. Links to games
  (`vita3k://launch/...`) work.
- Plain icons instead of the Liquid Glass one.
- No link-time optimization, so builds are quicker and the app may be slightly slower.
- The 3DS core isn't compiled here: without `core`, 3DS games don't run.

## How it works

| File | What it does |
| --- | --- |
| `Dockerfile` | Ubuntu with Swift, clang, CMake and [xtool](https://github.com/xtool-org/xtool) |
| `toolchain.cmake`, `triplets/` | Point CMake and vcpkg at the iOS SDK |
| `shims/`, `tools/` | Stand in for `xcrun` and Apple's `ar`, `libtool`, ... with LLVM's |
| `swift.cmake` | Compiles the Swift files, which CMake can't mix with C++ outside Xcode |
| `package.py` | What Xcode and `build-ios.sh` do after compiling: Info.plist, icons, the IPA |
