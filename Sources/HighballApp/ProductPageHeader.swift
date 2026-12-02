import SwiftUI

/// The shared Store and game listing header. Navigation and Back stay in the native stack.
struct ProductPageHeader<Icon: View, Actions: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entered = false
    let title: String
    let subtitle: String
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            icon()
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.largeTitle.bold()).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle).font(.title3).foregroundStyle(.secondary)
                actions().padding(.top, 5)
            }
            Spacer(minLength: 0)
        }
        .offset(y: entered || reduceMotion ? 0 : 7)
        .opacity(entered || reduceMotion ? 1 : 0.82)
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.23)) { entered = true }
        }
    }
}
