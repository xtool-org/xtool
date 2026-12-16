import Testing
@testable import Projserver

struct BuildEnvironmentTests {
    @Test
    func doesNotInheritTheInvokingEnvironment() {
        let environment = BuildEnvironment(invokedWith: [
            "PATH": "/Users/me/.local/state/fnm_multishells/123/bin:/usr/bin",
            "HOME": "/Users/me",
            "USER": "me",
            "LOGNAME": "me",
            "TMPDIR": "/var/folders/xy/T/",
            "TERM_SESSION_ID": "abc",
            "SDKROOT": "/some/sdk",
            // settings are read by xtool, not builds
            "XTL_HTTP_PROXY": "localhost:8080",
            "XTL_SIGNPOST": "1",
        ])
        #expect(environment.variables == [
            "PATH": BuildEnvironment.defaultPath,
            "HOME": "/Users/me",
            "USER": "me",
            "LOGNAME": "me",
            "TMPDIR": "/var/folders/xy/T/",
        ])
    }

    @Test
    func inheritsDeveloperDirectoryOnMacOS() {
        let developerDirectory = "/Applications/Xcode-beta.app/Contents/Developer"
        let environment = BuildEnvironment(invokedWith: ["DEVELOPER_DIR": developerDirectory])
        #if os(macOS)
        #expect(environment.variables["DEVELOPER_DIR"] == developerDirectory)
        #else
        #expect(environment.variables["DEVELOPER_DIR"] == nil)
        #endif
    }

    @Test
    func forwardsPrefixedVariables() {
        let environment = BuildEnvironment(invokedWith: [
            "PATH": "/opt/homebrew/bin:/usr/bin",
            "XTL_ENV_PATH": "/opt/homebrew/bin:/usr/bin",
            "XTL_ENV_FOO": "bar",
            "XTL_ENV_EMPTY": "",
            "XTL_ENV_": "ignored",
        ])
        #expect(environment.variables == [
            "PATH": "/opt/homebrew/bin:/usr/bin",
            "FOO": "bar",
            "EMPTY": "",
        ])
    }

    @Test
    func sameEnvironmentFromDifferentShellsIsEqual() {
        let terminal = BuildEnvironment(invokedWith: ["HOME": "/Users/me", "PATH": "/a:/usr/bin", "SHLVL": "2"])
        let editor = BuildEnvironment(invokedWith: ["HOME": "/Users/me", "PATH": "/b:/usr/bin", "VSCODE_PID": "1"])
        #expect(terminal == editor)
        #expect(terminal.digest == editor.digest)
    }

    @Test
    func digestDependsOnVariables() {
        let base = BuildEnvironment(invokedWith: [:])
        let forwarded = BuildEnvironment(invokedWith: ["XTL_ENV_FOO": "bar"])
        let other = BuildEnvironment(invokedWith: ["XTL_ENV_FOO": "baz"])
        #expect(Set([base.digest, forwarded.digest, other.digest]).count == 3)
        // name/value boundaries are unambiguous
        #expect(
            BuildEnvironment(variables: ["A": "B=C"]).digest != BuildEnvironment(variables: ["A=B": "C"]).digest
        )
    }

    @Test
    func persistentConfigurationOnlyHasPersistentSettings() {
        let configuration = PersistentConfiguration(invokedWith: [
            "XTL_HTTP_PROXY": "localhost:8080",
            "XTL_SIGNPOST": "1",
            "HOME": "/Users/me",
            "PATH": "/usr/bin",
        ])
        #expect(configuration.variables == ["XTL_HTTP_PROXY": "localhost:8080"])
    }
}
