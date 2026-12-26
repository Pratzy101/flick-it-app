import SwiftUI

/// Supplies the connection doctor card. Only the app target sets it (`DoctorView`); the share
/// extension compiles the same flick screen but leaves it empty and points to the app instead.
struct DoctorPresenter: Sendable {
    let make: @MainActor (SenderModel) -> AnyView
}

private struct DoctorPresenterKey: EnvironmentKey {
    static var defaultValue: DoctorPresenter? { nil }
}

extension EnvironmentValues {
    var doctorPresenter: DoctorPresenter? {
        get { self[DoctorPresenterKey.self] }
        set { self[DoctorPresenterKey.self] = newValue }
    }
}
