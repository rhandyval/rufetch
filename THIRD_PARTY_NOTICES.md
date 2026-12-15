# Third-party notices

RufEtch is licensed under the GNU General Public License, version 3 or later (see
[LICENSE](LICENSE)). It includes or ships the following third-party work. The same file is copied into
the app at `RufEtch.app/Contents/Resources/Licenses`.

The complete corresponding source of every RufEtch release, including the third-party code below and
the scripts that build it, is the tagged commit of that release in this repository.

## e2fsprogs 1.47.4: `mke2fs`

RufEtch ships `mke2fs` from [e2fsprogs](https://e2fsprogs.sourceforge.net/) by Theodore Ts'o and
contributors, as a separate executable in the app bundle. RufEtch runs it as its own program and does
not link it. `e2fsck` is built only for the tests and is not shipped.

- Source: `ThirdParty/e2fsprogs`. It holds unmodified upstream files, plus the configuration that
  upstream's `configure` generates. `scripts/vendor-e2fsprogs.sh` recreates it from the release
  tarball and checks the tarball's SHA-256.
- Licenses:
  - The programs and `lib/support`: GPL version 2. Some files carry the LGPL instead.
  - `lib/ext2fs` and `lib/e2p`: GNU Library General Public License version 2.
  - `lib/blkid`: GNU Lesser General Public License.
  - `lib/uuid`: BSD-style.
  - `lib/et`: MIT-style.
  - `lib/support/dict.c`: Kazlib license.
- Full texts:
  - GPL-2.0 and LGPL-2.0: `ThirdParty/e2fsprogs/NOTICE`, shipped as `e2fsprogs-NOTICE.txt`.
  - The `lib/uuid` license: `ThirdParty/e2fsprogs/COPYING.uuid`, shipped as
    `e2fsprogs-libuuid-COPYING.txt`.
  - The `lib/et` and `dict.c` notices are reproduced below.

`lib/et`:

```
Copyright 1987 by the Student Information Processing Board
of the Massachusetts Institute of Technology

Permission to use, copy, modify, and distribute this software and
its documentation for any purpose is hereby granted, provided that
the names of M.I.T. and the M.I.T. S.I.P.B. not be used in
advertising or publicity pertaining to distribution of the software
without specific, written prior permission.  M.I.T. and the
M.I.T. S.I.P.B. make no representations about the suitability of
this software for any purpose.  It is provided "as is" without
express or implied warranty.
```

`lib/support/dict.c`:

```
Dictionary Abstract Data Type
Copyright (C) 1997 Kaz Kylheku <kaz@ashi.footprints.net>

Free Software License:

All rights are reserved by the author, with the following exceptions:
Permission is granted to freely reproduce and distribute this software,
possibly in exchange for a fee, provided that this copyright notice appears
intact. Permission is also granted to adapt this software to produce
derivative works, as long as the modified versions carry this copyright
notice and additional notices stating that the work has been modified.
This source code may be translated into executable form and incorporated
into proprietary software; there is no requirement for such software to
contain a copyright notice related to this source.
```

## ms-sys boot records

The Windows 7 MBR and the FAT32 boot record that loads BOOTMGR come from
[ms-sys](https://ms-sys.sourceforge.io/), Copyright (C) 2009 Henrik Carlqvist and contributors, under
the GNU General Public License version 2 or later.

They are taken as shipped in [Rufus](https://github.com/pbatard/rufus) v4.15 (commit `6d8fbf9`, GPL
version 3 or later). `scripts/gen-boot-code.py` downloads them from that commit, checks their SHA-256
and writes `Sources/RufEtchCore/Partition/BootCode+Data.swift`. They are part of RufEtch and
distributed under its GPL-3.0-or-later license.
