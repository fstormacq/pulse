/// The code requirement `pulsed` must satisfy. scripts/signing/build-launcher.sh
/// replaces this placeholder with the signing certificate's hash when it builds
/// the committed launcher; built as is (swift build), the launcher refuses everything.
enum LauncherPin {
    static let requirement = "PINNED_REQUIREMENT_PLACEHOLDER"
}
