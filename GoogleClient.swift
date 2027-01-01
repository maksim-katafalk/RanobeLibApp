import Foundation

// An OAuth iOS client ID identifies the installed app and is public configuration.
enum GoogleClient {
    static func validated(_ value:String?) -> String? {
        guard let value else { return nil }
        let id = value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard id.utf8.count <= 256,
              id.range(of:"^[0-9]+-[A-Za-z0-9_-]+[.]apps[.]googleusercontent[.]com$",options:.regularExpression) != nil else { return nil }
        return id
    }
    static var builtIn:String? {
        validated(Bundle.main.object(forInfoDictionaryKey:"GIDClientID") as? String)
    }
    static func choose(linked:String,custom:String) -> String? {
        validated(linked) ?? builtIn ?? validated(custom)
    }
}
#if GOOGLE_CLIENT_TESTS
@main enum GoogleClientChecks {
    static func main() {
        let sample = "123456789-test.apps.googleusercontent.com"
        precondition(GoogleClient.validated("  \(sample)\n") == sample)
        precondition(GoogleClient.validated("") == nil)
        precondition(GoogleClient.validated("secret") == nil)
        precondition(GoogleClient.validated(sample+"/bad") == nil)
        precondition(GoogleClient.choose(linked:"",custom:sample) == sample)
        precondition(GoogleClient.choose(linked:sample,custom:"") == sample)
        print("Google client configuration checks passed")
    }
}
#endif
