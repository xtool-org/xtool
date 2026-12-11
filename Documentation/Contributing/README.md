# Contributing to xtool

## Code

When making code changes, please make sure to test them on both macOS and Linux if possible. If you can also test on Windows with WSL, that is ideal.

To build xtool for debugging, run `make` in the project directory. There are a few considerations depending on your host OS:

### macOS

On macOS, you'll firstly need to have Xcode set up.

The first time you run `make`, we'll try to detect your codesigning identity. If you have multiple, you'll see an interactive prompt to select the team you want to use. The team ID is saved to `./macOS/Support/Private-Team.xcconfig`. You can run `make team` to update it (or do so by hand).

After building, a symlink to the product will be created at `./macOS/Build/xtool`. We generate an Xcode project at `./macOS/XToolMac.xcodeproj` that you can open in order to work in Xcode.

### Linux

The easiest route is the project's development container. From the repository
root, run:

```sh
docker compose run --build --rm xtool make
```

The container builds the required libimobiledevice libraries. See
[Linux/README.md](/Linux/README.md) if you also need to connect an iOS device.

#### Native builds on Ubuntu 24.04 (Noble)

Ubuntu 24.04's `libimobiledevice-dev` (1.3.0) alone is not sufficient for
this checkout. It provides `libimobiledevice-1.0.pc`, but not
`libimobiledevice-glue-1.0.pc`. SwiftPM may suggest installing
`libimobiledevice-dev` even when it is already installed.

To build outside Docker, use the Swift version in the
[Dockerfile](/Dockerfile) and follow its `build-base` and `build-limd`
stages for the build tools, source versions, and configure flags. Build the
libraries in the same order: libplist, libimobiledevice-glue, libusbmuxd,
libtatsu, then libimobiledevice. For a native install, use a separate local
prefix rather than replacing Ubuntu's system libraries. Make sure that
`PKG_CONFIG_PATH` includes the directory containing that prefix's `.pc` files.

Before running `make`, check which libraries pkg-config sees:

```sh
pkg-config --variable=pcfiledir libimobiledevice-glue-1.0
pkg-config --variable=pcfiledir libimobiledevice-1.0
```

Both should print paths under your chosen prefix. A missing result means the
corresponding library is not visible to pkg-config; a system path for
`libimobiledevice-1.0` can mean that pkg-config is still picking Ubuntu's older
library instead of the one built from source.

## Debugging

Check out [./Debugging.md](./Debugging.md) for help with debugging xtool issues during development.

## Updating Documentation

The xtool documentation at <https://xtool.sh> is built with [swift-docc](https://github.com/swiftlang/swift-docc) and resides at [Documentation/xtool.docc](/Documentation/xtool.docc). It's hosted on Netlify, the configuration for which is in [netlify.toml](/netlify.toml).

When editing the DocC bundle, you can preview it with `make docs-preview`.

Once you make a pull request with your changes, we'll also generate a [Netlify Deploy Preview](https://docs.netlify.com/site-deploys/deploy-previews/) under your pull request. You can open this preview to see how the changes will look in production.
