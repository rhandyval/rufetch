import SwiftUI

/// One of the three numbered step cards on the main screen.
struct StepCard<Content: View>: View {
    let number: Int
    let title: String
    let symbol: String
    let done: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(done ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(0.08)))
                        .frame(width: 26, height: 26)
                    Text("\(number)").font(.system(size: 13, weight: .bold)).foregroundStyle(done ? .white : .secondary)
                }
                Text(title.uppercased()).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            }
            Image(systemName: symbol)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Theme.accent)
                .frame(height: 52)
            content
        }
        .padding(.horizontal, 16)
        .frame(width: 220, height: 250)
        .card(highlighted: done)
    }
}
