import SwiftUI

extension View {
    /// Dialog rule: a sheet, popover or alert whose main input is a text field gives it the caret as
    /// soon as it appears, so typing on a hardware keyboard goes straight in (Return submits, Esc
    /// cancels). On iOS the presentation animation swallows an immediate focus change, so it is set
    /// again once the sheet has settled.
    func initialFocus<Value: Hashable>(_ binding: FocusState<Value>.Binding, _ value: @autoclosure @escaping () -> Value) -> some View {
        defaultFocus(binding, value())
            .task {
                binding.wrappedValue = value()
                #if os(iOS)
                try? await Task.sleep(for: .milliseconds(350))
                binding.wrappedValue = value()
                #endif
            }
    }
}
