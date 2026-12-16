import SwiftUI

struct ConnectionStatusPill: View {
    let state: ConnectionBannerState

    nonisolated static func displayText(for state: ConnectionBannerState) -> String? {
        switch state {
        case .hidden: nil
        case .reconnecting: "Reconnecting…"
        case .offline("Connecting"): "Connecting…"
        case .offline("Pairing Pending"): "Pairing"
        case .offline: "Offline"
        }
    }

    var body: some View {
        if let label = Self.displayText(for: state) {
            let isAmber = label == "Reconnecting…" || label == "Connecting…" || label == "Pairing"
            HStack(spacing: 6) {
                Circle()
                    .fill(isAmber ? Color.orange : Color.secondary)
                    .frame(width: 7, height: 7)
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .glassEffect(.regular, in: .capsule)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel(fallback: label))
        }
    }

    private func accessibilityLabel(fallback: String) -> String {
        switch state {
        case .hidden: ""
        case .reconnecting: "Reconnecting"
        case .offline(let detail): detail.isEmpty ? fallback : detail
        }
    }
}
