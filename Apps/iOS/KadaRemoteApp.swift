import KadaClientKit
import KadaCore
import SwiftUI

@main
struct KadaRemoteApp: App {
    @State private var app: Result<AppModel, Error> = Result { try AppModel() }

    var body: some Scene {
        WindowGroup {
            switch app {
            case .success(let model): HomeView().environment(model).onOpenURL { model.open($0) }
            case .failure(let error): ContentUnavailableView("无法读取本机密钥", systemImage: "key.slash", description: Text(error.localizedDescription))
            }
        }
    }
}
