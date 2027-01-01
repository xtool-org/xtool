# Debugging

## Environment variables

Some environment variables that help with debugging. Use these as e.g. `XTL_FOO=1 xtool ...`

### General

- `XTL_DEBUG_ERRORS`: If xtool terminates with an error, it normally prints a user-friendly error description. Set `XTL_DEBUG_ERRORS=1` for more verbose error logging.

### Disk

- `XTL_DEBUG_TMP`: Set to `1` to log details when xtool creates/destroys temporary directories.
- `XTL_TMPDIR`: Control the location where xtool stores temporary directories and build output. Must be an absolute path. We also respect `XDG_CACHE_HOME` on Linux.

Each project's build output (e.g. `DerivedData`) is stored outside the project, in `proj/<name>-<hash>` inside xtool's cache directory. The hash is based on the project's path, so if you move or copy a project then the next build starts from scratch. There's a symlink to the current location at `xtool/.xtool-tmp/build` in the project.

Use `xtool dev clean` to delete a project's build output. xtool automatically deletes it if you haven't built the project in 30 days, or 7 days if the project no longer exists.

Caches that are independent of the project, like compiled SDK modules and LLVM CAS caches, are in `shared` inside xtool's cache directory. Every project uses these, so `xtool dev clean` leaves them alone. Use `xtool dev clean --all` to delete them, along with every project's build output.

### Building

- `XTL_ENV_<NAME>`: Builds don't inherit your shell environment. xtool hardcodes some env vars (like `PATH`) and forwards only a few others (like `HOME`). Set `XTL_ENV_<NAME>=<value>` to forward `<NAME>=<value>`. E.g. `XTL_ENV_FOO=BAR` sets `FOO=BAR` during the build, so that build scripts and package manifests have access to it.

### Project server

- `XTL_IDLE_TIMEOUT`: A project server will exit if it's idle (without clients) for this many seconds. Set to `0` to never exit. Default: 3 hours.

### Networking

- `XTL_DEV_LOG`: Regex. When making AppStoreConnect API requests, operation IDs that match the regex will log their response status and body. Set `XTL_DEV_LOG='.*'` to match all.
- `XTL_DISABLE_TLS_VALIDATION`: Set to `1` to disable all TLS validation on HTTP requests. Useful when using an MITM proxy to inspect API requests. Use sparingly, since disabling TLS is generally unsafe.
- `XTL_HTTP_PROXY`: non-Darwin only. Set to `<host>:<port>` to point the HTTP client to a proxy. e.g. `XTL_HTTP_PROXY=localhost:8080`. On Darwin (macOS/iOS), we instead use the system proxy configuration.
- `XTL_OMNISETTE_URL`: the server that xtool uses to generate machine identifiers for interacting with Apple APIs (when authenticating with a password instead of an ASC API key). If the default server is down, you can switch to a different one. There's a list at https://servers.sidestore.io/servers.json (look for `"kind": 2`).
