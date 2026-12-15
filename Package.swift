// swift-tools-version:5.9
import PackageDescription

/// e2fsprogs 1.47.4 (ThirdParty/e2fsprogs, from scripts/vendor-e2fsprogs.sh): the library files that
/// mke2fs and e2fsck link, as upstream's `make libs` compiles them.
let e2fsLibrarySources: [String] = {
    let et = ["com_err", "com_right", "error_message", "et_name", "init_et"]
    let e2p = ["crypto_mode", "encoding", "errcode", "feature", "fgetflags", "fgetproject", "fgetversion",
               "fsetflags", "fsetproject", "fsetversion", "getflags", "getversion", "hashstr", "iod", "ljs", "ls",
               "mntopts", "ostype", "parse_num", "pe", "percent", "pf", "ps", "setflags", "setversion", "uuid"]
    let ext2fs = ["alloc", "alloc_sb", "alloc_stats", "alloc_tables", "atexit", "badblocks", "bb_inode", "bitmaps",
                  "bitops", "blkmap64_ba", "blkmap64_rb", "blknum", "block", "bmap", "check_desc", "closefs",
                  "crc16", "crc32c", "csum", "dblist", "dblist_dir", "dir_iterate", "dirblock", "dirhash",
                  "expanddir", "ext2_err", "ext_attr", "extent", "fallocate", "fileio", "finddev", "flushb",
                  "freefs", "gen_bitmap", "gen_bitmap64", "get_num_dirs", "get_pathname", "getenv", "getsectsize",
                  "getsize", "hashmap", "i_block", "icount", "ind_block", "initialize", "inline", "inline_data",
                  "inode", "io_manager", "ismounted", "link", "llseek", "lookup", "mkdir", "mkjournal", "mmp",
                  "namei", "native", "newdir", "nls_utf8", "openfs", "orphan", "progress", "punch", "qcow2",
                  "rbtree", "read_bb", "read_bb_file", "res_gdt", "rw_bitmaps", "sha512", "sparse_io", "swapfs",
                  "symlink", "test_io", "undo_io", "unix_io", "unlink", "valid_blk", "version"]
    let uuid = ["clear", "compare", "copy", "gen_uuid", "isnull", "pack", "parse", "unpack", "unparse", "uuid_time"]
    let blkid = ["cache", "dev", "devname", "devno", "getsize", "llseek", "probe", "read", "resolve", "save", "tag",
                 "version"]
    let support = ["cstring", "devname", "dict", "mkquota", "parse_qtype", "plausible", "print_fs_flags", "prof_err",
                   "profile", "profile_helpers", "quotaio", "quotaio_tree", "quotaio_v2"]
    return [("et", et), ("e2p", e2p), ("ext2fs", ext2fs), ("uuid", uuid), ("blkid", blkid), ("support", support)]
        .flatMap { dir, names in names.map { "lib/\(dir)/\($0).c" } }
}()

/// e2fsprogs is C written for its own build: no warnings; no clang modules (its private uuid/uuid.h
/// would shadow the SDK's and break the Darwin module); and no DEBUG, which SwiftPM's debug builds
/// define and which turns on test programs inside the library.
let e2fsFlags = CSetting.unsafeFlags(["-w", "-fno-modules", "-UDEBUG"])

let package = Package(
    name: "RufEtch",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "RufEtch", targets: ["RufEtch"]),
        .executable(name: "rufetch-helper", targets: ["RufEtchHelper"]),
        .executable(name: "mke2fs", targets: ["mke2fs"]),
    ],
    targets: [
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        .systemLibrary(name: "CBzip2", path: "Sources/CBzip2"),
        .systemLibrary(name: "CLibproc", path: "Sources/CLibproc"),
        .systemLibrary(name: "CICU", path: "Sources/CICU"),
        .target(name: "RufEtchCore", dependencies: ["CZlib", "CBzip2", "CLibproc", "CICU"]),
        .executableTarget(name: "RufEtchHelper", dependencies: ["RufEtchCore"]),
        .executableTarget(name: "RufEtch", dependencies: ["RufEtchCore", "RufEtchBrand"]),
        // The logo's geometry and colours, shared by the app and the icon generator.
        .target(name: "RufEtchBrand"),
        .executableTarget(name: "make-icon", dependencies: ["RufEtchBrand"]),
        .target(name: "CE2fs", path: "ThirdParty/e2fsprogs",
                exclude: ["misc", "e2fsck", "version.h", "NOTICE", "COPYING.uuid"],
                sources: e2fsLibrarySources, publicHeadersPath: "public",
                cSettings: [.define("HAVE_CONFIG_H"), .headerSearchPath("lib"), e2fsFlags]),
        // mke2fs ships in the app and runs as its own program (it is GPLv2). e2fsck is for the tests only.
        .executableTarget(name: "mke2fs", dependencies: ["CE2fs"], path: "ThirdParty/e2fsprogs/misc",
                          sources: ["mke2fs.c", "util.c", "mk_hugefiles.c", "create_inode.c",
                                    "create_inode_libarchive.c", "default_profile.c"],
                          cSettings: [.define("HAVE_CONFIG_H"), .headerSearchPath("../lib"), e2fsFlags]),
        .executableTarget(name: "e2fsck", dependencies: ["CE2fs"], path: "ThirdParty/e2fsprogs/e2fsck",
                          sources: ["unix.c", "e2fsck.c", "super.c", "pass1.c", "pass1b.c", "pass2.c", "pass3.c",
                                    "pass4.c", "pass5.c", "journal.c", "badblocks.c", "util.c", "dirinfo.c",
                                    "dx_dirinfo.c", "ehandler.c", "problem.c", "message.c", "quota.c", "recovery.c",
                                    "region.c", "revoke.c", "ea_refcount.c", "rehash.c", "logfile.c", "sigcatcher.c",
                                    "readahead.c", "extents.c", "encrypted_files.c"],
                          cSettings: [.define("HAVE_CONFIG_H"), .headerSearchPath("../lib"), e2fsFlags]),
        .target(name: "TestFixtures", path: "Tests/TestFixtures"),
        .testTarget(name: "RufEtchCoreTests", dependencies: ["RufEtchCore", "CZlib", "CBzip2", "TestFixtures"]),
        .testTarget(name: "IntegrationTests", dependencies: ["RufEtchCore", "TestFixtures"]),
        .testTarget(name: "RufEtchBrandTests", dependencies: ["RufEtchBrand"]),
    ]
)
