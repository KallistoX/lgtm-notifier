/// Every error that the core itself throws. The app words the sentences. A new error type needs a case in `ErrorKind`, and the app does not build without
/// a sentence for it.
public protocol CoreError: Error, Equatable {
    var kind: ErrorKind { get }
}

public enum ErrorKind: Equatable, Sendable {
    case fetch(FetchError), signIn(SignInError), merge(MergeError), edit(EditError), relay(RelayError), slot(SlotError), pairing(PairingError)
}
