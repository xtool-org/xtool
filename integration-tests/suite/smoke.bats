setup() {
    bats_require_minimum_version 1.5.0
    bats_load_library bats-support
    bats_load_library bats-assert
}

@test "can run xtool" {
    xtool --version
}

@test "can build a fresh app" {
    xtool new --skip-setup MyApp
    cd MyApp
    xtool dev build
    llvm-objdump -p ./xtool/MyApp.app/MyApp | grep "\bcmd LC_BUILD_VERSION\b" -a2 | grep "\bplatform ios\b"
}

@test "components are installed" {
    run xtool xcode status
    assert_output --partial "Source: component (symlink to"
    run xtool darwin-toolchain status
    assert_output --partial "up to date"
}

@test "XTL_XCODE_APP can stand in for the xcode component" {
    export XTL_XCODE_APP="$XTL_TEST_XCODE_APP"
    run xtool xcode status
    assert_output --partial "Source: XTL_XCODE_APP"
}
