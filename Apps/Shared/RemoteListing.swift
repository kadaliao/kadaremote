import KadaClientKit
import KadaCore
import SwiftUI

enum RemoteSort: String, CaseIterable, Identifiable {
    case recent = "最近修改", name = "名称"
    var id: String { rawValue }
}

extension FileTransfers {
    /// What to show for `path`: nothing while another folder is still on screen.
    func entries(in path: String, matching search: String, sortedBy sort: RemoteSort) -> [DirectoryListing.Entry] {
        guard let listing, listing.path == path else { return [] }
        let found = search.isEmpty ? listing.entries : listing.entries.filter { $0.name.localizedCaseInsensitiveContains(search) }
        return switch sort {
        case .recent: found.sorted { $0.modified > $1.modified }
        case .name: found.sorted { ($0.isDirectory ? 0 : 1, $0.name.localizedLowercase) < ($1.isDirectory ? 0 : 1, $1.name.localizedLowercase) }
        }
    }
}
