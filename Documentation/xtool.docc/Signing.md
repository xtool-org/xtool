# Sign with an existing identity

Use an Apple Development certificate from a `.p12` file instead of letting xtool create one.

## Overview

By default, xtool creates a development certificate for you (and on free teams, revokes older certificates to make room). If you already have an Apple Development identity, you can tell xtool to use it instead:

```bash
xtool dev run --p12 ~/certs/development.p12
```

The same option works with `xtool dev build --sign` and `xtool install`.

xtool asks for the archive's password unless the `XTOOL_P12_PASSWORD` environment variable is set. The password is only used for the current command and is never stored.

The certificate must belong to the Apple Developer team you're logged in with, be an Apple Development certificate, and not be expired. If it isn't, the command fails with an explanation instead of silently creating a different certificate.

> Tip:
>
> To export an identity from Keychain Access, select the certificate and its private key, choose *File > Export Items*, and save as a `.p12` file.
